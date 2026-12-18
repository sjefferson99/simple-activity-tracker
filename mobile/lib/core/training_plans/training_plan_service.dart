import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../domain/models/sync_status.dart';
import '../../domain/training_plans/training_plan.dart';
import '../../domain/training_plans/training_plan_tolerance.dart';
import '../api/api_client.dart';
import '../api/api_exception.dart';
import '../api/dto/training_plan_dto.dart';
import '../auth/auth_service.dart';
import '../auth/auth_state.dart';
import '../sync/connectivity.dart';
import '../sync/file_run_store.dart';
import '../sync/run_store.dart';
import '../sync/sync_service.dart';
import '../version/api_compat.dart';
import 'training_plan_store.dart';

final trainingPlanServiceProvider = Provider<TrainingPlanService>((ref) {
  final service = TrainingPlanService(
    apiClient: ref.read(apiClientProvider),
    authService: ref.read(authServiceProvider),
    store: ref.read(trainingPlanStoreProvider),
    runStore: ref.read(runStoreProvider),
    connectivity: ref.read(connectivityMonitorProvider),
    runStatusChanges: ref.read(syncServiceProvider).statusChanges,
  );
  ref.onDispose(service.dispose);
  return service;
});

enum TrainingPlansAvailability {
  /// Not signed in to a server, and nothing cached.
  signedOut,

  /// The server is older than training plans (API level 15).
  unsupported,
  available,
}

/// What the training plans screens show: the plans (from the server, or
/// the cache when it can't be reached) with queued ticks already applied.
class TrainingPlansSnapshot {
  final TrainingPlansAvailability availability;
  final List<TrainingPlan> plans;

  /// Shown from the cache: the server couldn't be reached ([error] says
  /// why), or wasn't asked.
  final bool fromCache;
  final DateTime? cachedAt;
  final String? error;
  final List<String> notices;

  /// Ticks and unchecks not sent yet.
  final int queued;

  /// Being fetched from the server now: what's shown is the cache until it
  /// answers (or doesn't, which [error] then says).
  final bool refreshing;

  const TrainingPlansSnapshot({
    required this.availability,
    this.plans = const [],
    this.fromCache = false,
    this.cachedAt,
    this.error,
    this.notices = const [],
    this.queued = 0,
    this.refreshing = false,
  });

  TrainingPlan? planById(String id) => plans.where((p) => p.id == id).firstOrNull;

  TrainingPlansSnapshot copyWith({bool? refreshing, String? error, bool clearError = false}) =>
      TrainingPlansSnapshot(
        availability: availability,
        plans: plans,
        fromCache: fromCache,
        cachedAt: cachedAt,
        error: clearError ? null : error ?? this.error,
        notices: notices,
        queued: queued,
        refreshing: refreshing ?? this.refreshing,
      );
}

/// A request that needs the server now (building, starting, abandoning,
/// assigning): thrown with a message to show when it can't be made.
class TrainingPlanOfflineException implements Exception {
  final String message;

  const TrainingPlanOfflineException([this.message = 'This needs a connection to your server.']);

  @override
  String toString() => message;
}

/// Training plans on the phone (issue #312, docs/TRAINING-PLANS-PLAN.md §4):
/// fetches and caches them, queues ticks and unchecks so they work offline,
/// and replays the queue when it can (§4.3). A tick from a run on this phone
/// waits for that run's upload, then names its activity.
///
/// The replay runs on the same triggers as run uploads: a run uploading,
/// connectivity regained, the app resuming, a periodic check while anything
/// is queued, and a new tick. Single-flight, like SyncService.
class TrainingPlanService {
  final ApiClient _api;
  final AuthService _auth;
  final TrainingPlanStore _store;
  final RunStore _runStore;
  final ConnectivityMonitor _connectivity;

  final _changes = StreamController<void>.broadcast();
  final List<StreamSubscription<Object?>> _subscriptions = [];
  Timer? _periodic;
  Future<void>? _inFlight;
  bool _rerun = false;

  /// The uid of the tick being sent right now: unchecking it can't just
  /// drop it from the queue, as the server may already have it.
  String? _sending;

  TrainingPlanService({
    required ApiClient apiClient,
    required AuthService authService,
    required TrainingPlanStore store,
    required RunStore runStore,
    required ConnectivityMonitor connectivity,
    Stream<(String, SyncStatus)>? runStatusChanges,
    Duration? periodicInterval = const Duration(minutes: 1),
  }) : _api = apiClient,
       _auth = authService,
       _store = store,
       _runStore = runStore,
       _connectivity = connectivity {
    _subscriptions.add(_connectivity.onConnected.listen((_) => replay()));
    if (runStatusChanges != null) {
      _subscriptions.add(
        runStatusChanges.where((e) => e.$2 is SyncStatusUploaded).listen((_) => replay()),
      );
    }
    if (periodicInterval != null) {
      _periodic = Timer.periodic(periodicInterval, (_) async {
        if ((await _store.read()).queue.isNotEmpty) await replay();
      });
    }
  }

  void dispose() {
    for (final s in _subscriptions) {
      s.cancel();
    }
    _periodic?.cancel();
    _changes.close();
  }

  /// Fires whenever what [load] would give may have changed.
  Stream<void> get changes => _changes.stream;

  void _changed() {
    if (!_changes.isClosed) _changes.add(null);
  }

  void onAppResumed() => replay();

  // --- reading -----------------------------------------------------------------

  static String _owner(AuthState auth) => '${auth.serverUrl}|${auth.email ?? ''}';

  /// The plans, fresh from the server when [refresh] and it can be reached,
  /// else from the cache.
  Future<TrainingPlansSnapshot> load({bool refresh = true}) async {
    final auth = await _auth.currentState();
    String? error;
    var availability = TrainingPlansAvailability.available;
    if (refresh && auth.isSignedIn && auth.hasServerUrl) {
      try {
        final level = await _serverLevel(auth);
        if (level < ApiLevels.trainingPlans) {
          availability = TrainingPlansAvailability.unsupported;
        } else {
          await _fetchIntoCache(auth);
        }
      } on ApiException catch (e) {
        error = e.message;
      }
    }
    final local = await _store.read();
    final owned = auth.isSignedIn && local.cacheOwner == _owner(auth) ? local.cache : null;
    if (availability == TrainingPlansAvailability.unsupported) {
      return TrainingPlansSnapshot(availability: availability, notices: local.notices);
    }
    if (owned == null) {
      return TrainingPlansSnapshot(
        availability: auth.isSignedIn && auth.hasServerUrl
            ? TrainingPlansAvailability.available
            : TrainingPlansAvailability.signedOut,
        fromCache: true,
        error: error ?? (auth.isSignedIn ? null : 'Sign in to a server to use training plans.'),
        notices: local.notices,
        queued: local.queue.length,
      );
    }
    final plans = TrainingPlanJson.listFromJson(owned);
    return TrainingPlansSnapshot(
      availability: TrainingPlansAvailability.available,
      plans: [for (final plan in plans) _withQueued(plan, local.queue)],
      fromCache: error != null || !refresh,
      cachedAt: local.cachedAt,
      error: error,
      notices: local.notices,
      queued: local.queue.length,
    );
  }

  /// Whether to offer training plans at all: a cache for this account, or a
  /// server new enough. Never throws.
  Future<bool> isAvailable() async {
    final auth = await _auth.currentState();
    if (!auth.isSignedIn || !auth.hasServerUrl) return false;
    final local = await _store.read();
    if (local.cacheOwner == _owner(auth) && local.cache != null) return true;
    try {
      return await _serverLevel(auth) >= ApiLevels.trainingPlans;
    } on ApiException {
      return false;
    }
  }

  TrainingPlan _withQueued(TrainingPlan plan, List<PendingTick> queue) {
    final attempt = plan.activeAttempt;
    if (attempt == null) return plan;
    return plan.withActiveAttempt(withPendingTicks(attempt, plan.steps, queue));
  }

  Future<int> _serverLevel(AuthState auth) async {
    final info = await _api.getServerInfo(baseUrl: auth.serverUrl!, token: auth.token!);
    return info.apiLevel;
  }

  Future<void> _fetchIntoCache(AuthState auth) async {
    final list = await _api.listTrainingPlans(baseUrl: auth.serverUrl!, token: auth.token!);
    await _store.update(
      (s) =>
          s.copyWith(cacheOwner: _owner(auth), cache: list.raw, cachedAt: DateTime.now().toUtc()),
    );
    _changed();
  }

  // --- ticks (queued, work offline) ----------------------------------------------

  /// Ticks a run of [step] in [attempt]: from a run on this phone
  /// ([clientRunId]) or marked done. Returns the tick's uid, to uncheck it.
  Future<String> tick({
    required String trainingPlanId,
    required String attemptId,
    required String stepId,
    required int repeat,
    String? clientRunId,
    DateTime? completedAt,
    ToleranceVerdictInfo? tolerance,
  }) async {
    final uid = const Uuid().v4();
    await _enqueue(
      PendingTickPut(
        uid: uid,
        attemptId: attemptId,
        trainingPlanId: trainingPlanId,
        stepId: stepId,
        repeat: repeat,
        completedAt: (completedAt ?? DateTime.now()).toUtc(),
        clientRunId: clientRunId,
        tolerance: tolerance?.verdict,
        toleranceRatio: tolerance?.ratio,
      ),
    );
    return uid;
  }

  /// Unchecks a tick. One still queued is just taken out of the queue.
  Future<void> uncheck({
    required String trainingPlanId,
    required String attemptId,
    required String uid,
  }) => _enqueue(PendingTickDelete(uid: uid, attemptId: attemptId, trainingPlanId: trainingPlanId));

  Future<void> _enqueue(PendingTick op) async {
    await _store.update((s) {
      final queue = [...s.queue];
      if (op is PendingTickDelete &&
          op.uid != _sending &&
          queue.any((q) => q is PendingTickPut && q.uid == op.uid)) {
        // Never sent: forget it rather than send it and take it back.
        queue.removeWhere((q) => q.uid == op.uid);
      } else {
        queue.add(op);
      }
      return s.copyWith(queue: queue);
    });
    _changed();
    unawaited(replay());
  }

  Future<void> dismissNotices() async {
    await _store.update((s) => s.copyWith(notices: const []));
    _changed();
  }

  // --- replay ----------------------------------------------------------------------

  /// Sends what's queued, in order. Returns once the pass is done.
  Future<void> replay() {
    final running = _inFlight;
    if (running != null) {
      _rerun = true;
      return running;
    }
    final pass = _replay().catchError((_) {});
    _inFlight = pass;
    pass.whenComplete(() {
      _inFlight = null;
      if (_rerun) {
        _rerun = false;
        replay();
      }
    });
    return pass;
  }

  Future<void> _replay() async {
    var local = await _store.read();
    if (local.queue.isEmpty) return;
    if (!await _connectivity.isConnected) return;
    final auth = await _auth.currentState();
    if (!auth.isSignedIn || !auth.hasServerUrl) return;
    try {
      if (await _serverLevel(auth) < ApiLevels.trainingPlans) return;
    } on ApiException {
      return;
    }

    final runs = {for (final r in await _runStore.listAll()) r.clientRunId: r};
    var sent = false;
    // A uid whose tick waits for its run: its uncheck waits too.
    final waiting = <String>{};
    for (final op in local.queue) {
      if (waiting.contains(op.uid)) continue;
      String? activityId;
      if (op is PendingTickPut) {
        activityId = op.activityId;
        final clientRunId = op.clientRunId;
        if (activityId == null && clientRunId != null) {
          final run = runs[clientRunId];
          if (run != null) {
            final status = run.syncStatus;
            if (status is! SyncStatusUploaded) {
              waiting.add(op.uid);
              continue;
            }
            activityId = status.serverRunId;
          }
          // A run deleted from the phone before it uploaded: the tick
          // stays, as marked done (§2.5's rule for a deleted activity).
        }
      }
      _sending = op is PendingTickPut ? op.uid : null;
      final (_Outcome, String?) result;
      try {
        result = await _send(auth, op, activityId);
      } finally {
        _sending = null;
      }
      final (outcome, reason) = result;
      if (outcome == _Outcome.stop) break;
      sent = true;
      local = await _store.update((s) {
        final notice = outcome == _Outcome.dropped ? _dropNotice(s, op, reason) : null;
        return s.copyWith(
          queue: [
            for (final q in s.queue)
              if (!(q.uid == op.uid && q.runtimeType == op.runtimeType)) q,
          ],
          notices: notice == null ? null : [...s.notices, notice],
        );
      });
      _changed();
    }
    if (sent) {
      try {
        await _fetchIntoCache(auth);
      } on ApiException {
        // The next refresh picks it up.
      }
    }
  }

  /// What became of [op], and why it was dropped.
  Future<(_Outcome, String?)> _send(AuthState auth, PendingTick op, String? activityId) async {
    try {
      switch (op) {
        case PendingTickPut():
          await _api.putTrainingPlanCompletion(
            baseUrl: auth.serverUrl!,
            token: auth.token!,
            attemptId: op.attemptId,
            uid: op.uid,
            request: TrainingPlanCompletionRequestDto(
              stepId: op.stepId,
              repeat: op.repeat,
              activityId: activityId,
              completedAt: activityId == null ? op.completedAt : null,
            ),
          );
        case PendingTickDelete():
          await _api.deleteTrainingPlanCompletion(
            baseUrl: auth.serverUrl!,
            token: auth.token!,
            attemptId: op.attemptId,
            uid: op.uid,
          );
      }
      return (_Outcome.sent, null);
    } on ApiRejectedException catch (e) {
      final code = e.errorField('code');
      // Already there: what the queue wanted is true.
      if (code == 'already_counted') return (_Outcome.sent, null);
      final reason = switch (code) {
        'attempt_abandoned' => 'that attempt was abandoned',
        'step_removed' => 'that step was removed from the plan',
        'invalid_repeat' => 'that run is no longer in the step',
        _ when e.statusCode == 404 => 'the training plan or attempt is gone',
        _ => e.message,
      };
      return (_Outcome.dropped, reason);
    } on ApiException {
      // Offline, a server error, or signed out: try again later.
      return (_Outcome.stop, null);
    }
  }

  String _dropNotice(TrainingPlanLocalState s, PendingTick op, String? reason) {
    final plans = s.cache == null
        ? const <TrainingPlan>[]
        : TrainingPlanJson.listFromJson(s.cache!);
    final name = plans.where((p) => p.id == op.trainingPlanId).firstOrNull?.name;
    final what = op is PendingTickDelete ? 'An uncheck' : 'A tick';
    return "$what${name == null ? '' : ' for $name'} wasn't saved: ${reason ?? 'the server refused it'}.";
  }

  // --- online only (§4.3) -----------------------------------------------------------

  Future<AuthState> _online() async {
    final auth = await _auth.currentState();
    if (!auth.isSignedIn || !auth.hasServerUrl) {
      throw const TrainingPlanOfflineException('Sign in to a server first.');
    }
    if (!await _connectivity.isConnected) throw const TrainingPlanOfflineException();
    return auth;
  }

  Future<T> _withServer<T>(Future<T> Function(AuthState auth) call) async {
    final auth = await _online();
    final result = await call(auth);
    try {
      await _fetchIntoCache(auth);
    } on ApiException {
      // Shown from the cache until the next refresh.
    }
    return result;
  }

  Future<TrainingPlan> create(TrainingPlanSaveRequestDto request) => _withServer(
    (auth) =>
        _api.createTrainingPlan(baseUrl: auth.serverUrl!, token: auth.token!, request: request),
  );

  Future<TrainingPlan> update(String planId, TrainingPlanSaveRequestDto request) => _withServer(
    (auth) => _api.updateTrainingPlan(
      baseUrl: auth.serverUrl!,
      token: auth.token!,
      planId: planId,
      request: request,
    ),
  );

  Future<void> delete(String planId) => _withServer(
    (auth) => _api.deleteTrainingPlan(baseUrl: auth.serverUrl!, token: auth.token!, planId: planId),
  );

  /// A template copied into an own plan to change (#313).
  Future<TrainingPlan> copy(String planId) => _withServer(
    (auth) => _api.copyTrainingPlan(baseUrl: auth.serverUrl!, token: auth.token!, planId: planId),
  );

  Future<TrainingPlanAttempt> start(String planId) => _withServer(
    (auth) => _api.startTrainingPlanAttempt(
      baseUrl: auth.serverUrl!,
      token: auth.token!,
      planId: planId,
      uid: const Uuid().v4(),
    ),
  );

  Future<void> abandon(String attemptId) async {
    await _withServer(
      (auth) => _api.abandonTrainingPlanAttempt(
        baseUrl: auth.serverUrl!,
        token: auth.token!,
        attemptId: attemptId,
      ),
    );
  }

  Future<List<TrainingPlanAttempt>> attempts(String planId) async {
    final auth = await _online();
    return _api.listTrainingPlanAttempts(
      baseUrl: auth.serverUrl!,
      token: auth.token!,
      planId: planId,
    );
  }

  Future<TrainingPlanToleranceCheckDto> checkActivity({
    required String attemptId,
    required String stepId,
    required String activityId,
  }) async {
    final auth = await _online();
    return _api.checkTrainingPlanTolerance(
      baseUrl: auth.serverUrl!,
      token: auth.token!,
      attemptId: attemptId,
      stepId: stepId,
      activityId: activityId,
    );
  }

  /// Counts an activity already on the server toward a run (T9).
  Future<void> assign({
    required String attemptId,
    required String stepId,
    required int repeat,
    required String activityId,
  }) => _withServer(
    (auth) => _api.putTrainingPlanCompletion(
      baseUrl: auth.serverUrl!,
      token: auth.token!,
      attemptId: attemptId,
      uid: const Uuid().v4(),
      request: TrainingPlanCompletionRequestDto(
        stepId: stepId,
        repeat: repeat,
        activityId: activityId,
      ),
    ),
  );
}

/// The phone's own verdict for a run, kept with its queued tick.
class ToleranceVerdictInfo {
  final ToleranceVerdict verdict;
  final double? ratio;

  const ToleranceVerdictInfo(this.verdict, this.ratio);
}

enum _Outcome { sent, dropped, stop }
