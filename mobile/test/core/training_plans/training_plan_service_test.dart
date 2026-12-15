import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/api_exception.dart';
import 'package:simple_activity_tracker/core/api/dto/server_info_dto.dart';
import 'package:simple_activity_tracker/core/auth/auth_service.dart';
import 'package:simple_activity_tracker/core/auth/auth_state.dart';
import 'package:simple_activity_tracker/core/training_plans/training_plan_service.dart';
import 'package:simple_activity_tracker/core/training_plans/training_plan_store.dart';
import 'package:simple_activity_tracker/core/version/api_compat.dart';
import 'package:simple_activity_tracker/domain/models/sync_status.dart';

import '../../fakes/fake_api_client.dart';
import '../../fakes/fake_connectivity_monitor.dart';
import '../../fakes/fake_run_store.dart';
import '../../fakes/run_records.dart';
import '../../fakes/training_plans.dart';

class _SignedIn extends AuthService {
  _SignedIn() : super(apiClient: FakeApiClient());

  @override
  Future<AuthState> currentState() async =>
      const AuthState(serverUrl: 'https://runner.example.com', token: 't', email: 'me@example.com');
}

void main() {
  late Directory dir;
  late FakeApiClient api;
  late FakeRunStore runs;
  late FakeConnectivityMonitor connectivity;
  late TrainingPlanStore store;
  late TrainingPlanService service;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('training_plan_service_test');
    api = FakeApiClient()..trainingPlansJson = trainingPlansJson();
    runs = FakeRunStore();
    connectivity = FakeConnectivityMonitor();
    store = TrainingPlanStore(dirOverride: dir.path);
    service = TrainingPlanService(
      apiClient: api,
      authService: _SignedIn(),
      store: store,
      runStore: runs,
      connectivity: connectivity,
      periodicInterval: null,
    );
  });

  tearDown(() {
    service.dispose();
    connectivity.dispose();
    dir.deleteSync(recursive: true);
  });

  Future<void> tickWeek1({String? clientRunId}) => service.tick(
    trainingPlanId: 'tp-c25k',
    attemptId: 'att-1',
    stepId: 'step-1',
    repeat: 1,
    clientRunId: clientRunId,
    completedAt: DateTime.utc(2026, 12, 14, 7),
  );

  test('loads from the server and keeps the list for offline use', () async {
    final online = await service.load();
    expect(online.availability, TrainingPlansAvailability.available);
    expect(online.fromCache, isFalse);
    expect(online.plans.map((p) => p.name), ['C25K', 'Spare']);

    api.trainingPlanFailure = const ApiNetworkException('offline');
    final offline = await service.load();
    expect(offline.fromCache, isTrue);
    expect(offline.error, 'offline');
    expect(offline.plans.first.activeAttempt!.id, 'att-1');
    expect(offline.cachedAt, isNotNull);
    expect(await service.isAvailable(), isTrue);
  });

  test('a server below training plans: unsupported, never asked for them', () async {
    api.getServerInfoHandler = ({required baseUrl, required token}) async => const ServerInfoDto(
      version: '1.3.0',
      apiLevel: ApiLevels.trainingPlans - 1,
      minAppApiLevel: 0,
    );
    final snapshot = await service.load();
    expect(snapshot.availability, TrainingPlansAvailability.unsupported);
    expect(api.listTrainingPlansCallCount, 0);
    expect(await service.isAvailable(), isFalse);

    // A tick queued meanwhile isn't sent to it.
    await service.load(refresh: false);
    await tickWeek1();
    await service.replay();
    expect(api.completionPuts, isEmpty);
  });

  test("a run's tick waits for its upload, then names the activity", () async {
    await service.load();
    runs.seed(recordOf('run-1', meters: 3000, daysAgo: 0));
    connectivity.connected = true;
    await tickWeek1(clientRunId: 'run-1');
    await service.replay();
    expect(api.completionPuts, isEmpty);
    // Shown as done meanwhile, marked not sent.
    final queued = (await service.load(refresh: false)).plans.first.activeAttempt!;
    expect((queued.done, queued.nextRepeat, queued.hasPending), (1, 2, true));

    await runs.updateSyncStatus('run-1', const SyncStatusUploaded(serverRunId: 'act-9'));
    await service.replay();
    final (attemptId, uid, request) = api.completionPuts.single;
    expect(
      (attemptId, request.stepId, request.repeat, request.activityId),
      ('att-1', 'step-1', 1, 'act-9'),
    );
    // The server takes the activity's own end time.
    expect(request.completedAt, isNull);
    expect(uid, isNotEmpty);
    expect((await store.read()).queue, isEmpty);

    // Sent once: another pass has nothing to send.
    await service.replay();
    expect(api.completionPuts, hasLength(1));
  });

  test('a run deleted from the phone before uploading counts as marked done', () async {
    await service.load();
    await tickWeek1(clientRunId: 'gone');
    await service.replay();
    final (_, _, request) = api.completionPuts.single;
    expect(request.activityId, isNull);
    expect(request.completedAt, DateTime.utc(2026, 12, 14, 7));
  });

  test('offline: ticks wait and are sent when the connection is back', () async {
    await service.load();
    connectivity.goOffline();
    await tickWeek1();
    await service.replay();
    expect(api.completionPuts, isEmpty);
    expect((await store.read()).queue, hasLength(1));

    connectivity.goOnline();
    await Future<void>.delayed(Duration.zero);
    await service.replay();
    expect(api.completionPuts, hasLength(1));
  });

  test('a server error keeps the queue for later', () async {
    await service.load();
    api.completionFailure = const ApiServerException('down', statusCode: 503);
    await tickWeek1();
    await service.replay();
    expect((await store.read()).queue, hasLength(1));
    expect((await store.read()).notices, isEmpty);
  });

  test('unchecking a tick never sent just forgets it', () async {
    await service.load();
    connectivity.goOffline();
    await tickWeek1();
    final uid = (await store.read()).queue.single.uid;
    await service.uncheck(trainingPlanId: 'tp-c25k', attemptId: 'att-1', uid: uid);
    expect((await store.read()).queue, isEmpty);
    connectivity.goOnline();
    await service.replay();
    expect(api.completionPuts, isEmpty);
    expect(api.completionDeletes, isEmpty);
  });

  test('unchecking a tick while it is being sent still takes it back', () async {
    await service.load();
    final gate = Completer<void>();
    api.completionGate = gate.future;
    await tickWeek1(); // Starts sending it.
    final uid = (await store.read()).queue.single.uid;
    await Future<void>.delayed(Duration.zero);

    await service.uncheck(trainingPlanId: 'tp-c25k', attemptId: 'att-1', uid: uid);
    gate.complete();
    await service.replay();
    await service.replay();

    expect(api.completionPuts.map((p) => p.$2), [uid]);
    expect(api.completionDeletes, [('att-1', uid)]);
    expect((await store.read()).queue, isEmpty);
  });

  test('unchecking a server tick is queued and sent', () async {
    api.trainingPlansJson = trainingPlansJson(completions: [completionJson(uid: 'c1')]);
    await service.load();
    await service.uncheck(trainingPlanId: 'tp-c25k', attemptId: 'att-1', uid: 'c1');
    await service.replay();
    expect(api.completionDeletes, [('att-1', 'c1')]);
  });

  test('a tick for an abandoned attempt is dropped, with a notice', () async {
    await service.load();
    api.completionFailure = const ApiRejectedException(
      'abandoned',
      statusCode: 409,
      errorBody: {'code': 'attempt_abandoned'},
    );
    await tickWeek1();
    await service.replay();
    final local = await store.read();
    expect(local.queue, isEmpty);
    expect(local.notices.single, "A tick for C25K wasn't saved: that attempt was abandoned.");
    await service.dismissNotices();
    expect((await store.read()).notices, isEmpty);
  });

  test('already counted is what the queue wanted: no notice', () async {
    await service.load();
    api.completionFailure = const ApiRejectedException(
      'counted',
      statusCode: 409,
      errorBody: {'code': 'already_counted'},
    );
    await tickWeek1();
    await service.replay();
    final local = await store.read();
    expect(local.queue, isEmpty);
    expect(local.notices, isEmpty);
  });

  test('building, starting and assigning need a connection', () async {
    connectivity.goOffline();
    await expectLater(service.start('tp-spare'), throwsA(isA<TrainingPlanOfflineException>()));
    connectivity.goOnline();
    await service.start('tp-spare');
    expect(api.startedAttempts, ['tp-spare']);
    // The list is fetched again afterwards.
    expect(api.listTrainingPlansCallCount, 1);
  });

  test("another account's cache isn't shown", () async {
    await service.load();
    await store.update((s) => s.copyWith(cacheOwner: 'https://other|someone'));
    api.trainingPlanFailure = const ApiNetworkException('offline');
    final snapshot = await service.load();
    expect(snapshot.plans, isEmpty);
  });
}
