import 'dart:io';

import 'package:simple_activity_tracker/core/api/api_client.dart';
import 'package:simple_activity_tracker/core/api/api_exception.dart';
import 'package:simple_activity_tracker/core/api/dto/activity_list_item_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/analysis_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/device_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/live_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/login_response_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/longest_activity_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/run_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/server_info_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/split_config_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/split_source_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/training_plan_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/user_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/user_settings_dto.dart';
import 'package:simple_activity_tracker/core/version/api_compat.dart';
import 'package:simple_activity_tracker/domain/models/run_summary.dart';
import 'package:simple_activity_tracker/domain/training_plans/training_plan.dart';

/// A scriptable [ApiClient] test double. Each method defers to a settable
/// handler field defaulting to a reasonable success response, so a test only
/// overrides the handler(s) it actually cares about. Calls are recorded for
/// assertions on retry counts / ordering.
class FakeApiClient implements ApiClient {
  final List<RunSummary> uploadCalls = [];

  /// The `serverApiLevel` each [uploadRun] call was shaped for, in order.
  final List<int> uploadApiLevels = [];
  int uploadCallCount = 0;
  int getServerInfoCallCount = 0;

  /// Defaults to a server at the app's own API level — override to simulate
  /// an older ([ServerInfoDto.legacy]) or incompatible server.
  Future<ServerInfoDto> Function({required String baseUrl, required String token})?
  getServerInfoHandler;
  int getAnalysisCallCount = 0;
  int getActivityCallCount = 0;

  Future<LoginResponseDto> Function({
    required String baseUrl,
    required String email,
    required String password,
    required String deviceName,
  })?
  loginHandler;

  Future<RunDto> Function({
    required String baseUrl,
    required String token,
    required RunSummary summary,
    required File gpxFile,
  })?
  uploadRunHandler;

  Future<AnalysisDto> Function({
    required String baseUrl,
    required String token,
    required String serverRunId,
  })?
  getAnalysisHandler;

  Future<RunDto> Function({
    required String baseUrl,
    required String token,
    required String serverRunId,
  })?
  getActivityHandler;

  Future<ActivityListResponseDto> Function({
    required String baseUrl,
    required String token,
    String? cursor,
    int limit,
  })?
  listActivitiesHandler;

  final List<SplitConfigSaveRequestDto> saveSplitConfigCalls = [];
  int deleteSplitConfigCallCount = 0;

  Future<List<SplitConfigDto>> Function({required String baseUrl, required String token})?
  listSplitConfigsHandler;

  Future<SplitConfigDto> Function({
    required String baseUrl,
    required String token,
    required SplitConfigSaveRequestDto request,
  })?
  saveSplitConfigHandler;

  final List<(String, SplitConfigSaveRequestDto)> updateSplitConfigPlanCalls = [];

  Future<SplitConfigDto> Function({
    required String baseUrl,
    required String token,
    required String configId,
    required SplitConfigSaveRequestDto request,
  })?
  updateSplitConfigPlanHandler;

  Future<void> Function({required String baseUrl, required String token, required String configId})?
  deleteSplitConfigHandler;

  @override
  Future<LoginResponseDto> login({
    required String baseUrl,
    required String email,
    required String password,
    required String deviceName,
  }) {
    final handler = loginHandler;
    if (handler != null) {
      return handler(
        baseUrl: baseUrl,
        email: email,
        password: password,
        deviceName: deviceName,
      );
    }
    return Future.value(
      LoginResponseDto(
        token: 'fake-token',
        device: DeviceDto(
          id: 'd1',
          name: deviceName,
          createdAt: DateTime.utc(2026),
          lastUsedAt: null,
        ),
        user: UserDto(
          id: 'u1',
          email: email,
          displayName: 'Runner',
          isAdmin: false,
        ),
      ),
    );
  }

  @override
  Future<void> logout({required String baseUrl, required String token}) async {}

  @override
  Future<UserDto> me({required String baseUrl, required String token}) {
    return Future.value(
      const UserDto(
        id: 'u1',
        email: 'runner@example.com',
        displayName: 'Runner',
        isAdmin: false,
      ),
    );
  }

  @override
  Future<ServerInfoDto> getServerInfo({required String baseUrl, required String token}) {
    getServerInfoCallCount++;
    final handler = getServerInfoHandler;
    if (handler != null) return handler(baseUrl: baseUrl, token: token);
    return Future.value(
      const ServerInfoDto(version: '1.3.0', apiLevel: kAppApiLevel, minAppApiLevel: 0),
    );
  }

  @override
  Future<RunDto> uploadRun({
    required String baseUrl,
    required String token,
    required RunSummary summary,
    required File gpxFile,
    required int serverApiLevel,
  }) {
    uploadCallCount++;
    uploadCalls.add(summary);
    uploadApiLevels.add(serverApiLevel);
    final handler = uploadRunHandler;
    if (handler != null) {
      return handler(
        baseUrl: baseUrl,
        token: token,
        summary: summary,
        gpxFile: gpxFile,
      );
    }
    return Future.value(
      RunDto(
        id: 'server-${summary.clientRunId}',
        clientRunId: summary.clientRunId,
        startedAt: summary.startedAt,
        endedAt: summary.endedAt,
        activityType: summary.activityMode.name,
        title: null,
        notes: null,
        deviceName: null,
        clientSummary: summary.toJson(),
        sourcePlatform: summary.sourcePlatform,
        sourceAppVersion: summary.sourceAppVersion,
        analysis: const AnalysisDto(status: 'pending', result: null),
        tags: const [],
        splitPlan: null,
      ),
    );
  }

  @override
  Future<AnalysisDto> getAnalysis({
    required String baseUrl,
    required String token,
    required String serverRunId,
  }) {
    getAnalysisCallCount++;
    final handler = getAnalysisHandler;
    if (handler != null) {
      return handler(baseUrl: baseUrl, token: token, serverRunId: serverRunId);
    }
    return Future.value(const AnalysisDto(status: 'pending', result: null));
  }

  @override
  Future<RunDto> getActivity({
    required String baseUrl,
    required String token,
    required String serverRunId,
  }) {
    getActivityCallCount++;
    final handler = getActivityHandler;
    if (handler != null) {
      return handler(baseUrl: baseUrl, token: token, serverRunId: serverRunId);
    }
    return Future.value(
      RunDto(
        id: serverRunId,
        clientRunId: 'client-$serverRunId',
        startedAt: DateTime.utc(2026),
        endedAt: DateTime.utc(2026, 1, 1, 0, 30),
        activityType: 'running',
        title: null,
        notes: null,
        deviceName: null,
        clientSummary: const {},
        sourcePlatform: 'android',
        sourceAppVersion: '1.0.0+1',
        analysis: const AnalysisDto(status: 'pending', result: null),
        tags: const [],
        splitPlan: null,
      ),
    );
  }

  @override
  Future<ActivityListResponseDto> listActivities({
    required String baseUrl,
    required String token,
    String? cursor,
    int limit = 50,
  }) {
    final handler = listActivitiesHandler;
    if (handler != null) {
      return handler(baseUrl: baseUrl, token: token, cursor: cursor, limit: limit);
    }
    return Future.value(const ActivityListResponseDto(activities: [], nextCursor: null));
  }

  @override
  Future<List<SplitConfigDto>> listSplitConfigs({
    required String baseUrl,
    required String token,
  }) {
    final handler = listSplitConfigsHandler;
    if (handler != null) return handler(baseUrl: baseUrl, token: token);
    return Future.value(const []);
  }

  @override
  Future<SplitConfigDto> saveSplitConfig({
    required String baseUrl,
    required String token,
    required SplitConfigSaveRequestDto request,
  }) {
    saveSplitConfigCalls.add(request);
    final handler = saveSplitConfigHandler;
    if (handler != null) {
      return handler(baseUrl: baseUrl, token: token, request: request);
    }
    final now = DateTime.utc(2026);
    return Future.value(
      SplitConfigDto(id: 'sc1', name: request.name, plan: request.plan, createdAt: now, updatedAt: now),
    );
  }

  @override
  Future<SplitConfigDto> updateSplitConfigPlan({
    required String baseUrl,
    required String token,
    required String configId,
    required SplitConfigSaveRequestDto request,
  }) {
    updateSplitConfigPlanCalls.add((configId, request));
    final handler = updateSplitConfigPlanHandler;
    if (handler != null) {
      return handler(baseUrl: baseUrl, token: token, configId: configId, request: request);
    }
    final now = DateTime.utc(2026);
    return Future.value(
      SplitConfigDto(id: configId, name: request.name, plan: request.plan, createdAt: now, updatedAt: now),
    );
  }

  @override
  Future<void> deleteSplitConfig({
    required String baseUrl,
    required String token,
    required String configId,
  }) {
    deleteSplitConfigCallCount++;
    final handler = deleteSplitConfigHandler;
    if (handler != null) {
      return handler(baseUrl: baseUrl, token: token, configId: configId);
    }
    return Future.value();
  }

  // --- editable templates (issue #298) --------------------------------------

  final List<(String, SplitConfigSaveRequestDto)> customiseSplitConfigCalls = [];
  final List<String> resetSplitConfigCalls = [];
  final List<(String, bool)> copySplitConfigCalls = [];

  Future<SplitConfigDto> Function({
    required String configId,
    required SplitConfigSaveRequestDto request,
  })?
  customiseSplitConfigHandler;

  Future<SplitConfigDto> Function({required String configId})? resetSplitConfigHandler;

  Future<SplitConfigDto> Function({required String configId, required bool original})?
  copySplitConfigHandler;

  @override
  Future<SplitConfigDto> customiseSplitConfig({
    required String baseUrl,
    required String token,
    required String configId,
    required SplitConfigSaveRequestDto request,
  }) {
    customiseSplitConfigCalls.add((configId, request));
    final handler = customiseSplitConfigHandler;
    if (handler != null) return handler(configId: configId, request: request);
    final now = DateTime.utc(2026);
    return Future.value(
      SplitConfigDto(
        id: configId,
        name: request.name,
        plan: request.plan,
        createdAt: now,
        updatedAt: now,
        readOnly: true,
        customisable: true,
        modified: true,
      ),
    );
  }

  @override
  Future<SplitConfigDto> resetSplitConfig({
    required String baseUrl,
    required String token,
    required String configId,
  }) {
    resetSplitConfigCalls.add(configId);
    final handler = resetSplitConfigHandler;
    if (handler != null) return handler(configId: configId);
    return Future.error(StateError('no resetSplitConfigHandler'));
  }

  @override
  Future<SplitConfigDto> copySplitConfig({
    required String baseUrl,
    required String token,
    required String configId,
    required bool original,
  }) {
    copySplitConfigCalls.add((configId, original));
    final handler = copySplitConfigHandler;
    if (handler != null) return handler(configId: configId, original: original);
    return Future.error(StateError('no copySplitConfigHandler'));
  }

  // --- split library (issue #143) -------------------------------------------
  // In memory: folder switches and removals change [splitSources], so the
  // Library screen re-reads what it just changed.

  SplitSourceListDto splitSources = const SplitSourceListDto(sources: [], canAdd: true);
  SplitSourceSyncDto syncResult = const SplitSourceSyncDto(ok: true, added: 2);
  String exportJson = '{"format": "sat-split-configs", "version": 1, "configs": []}';
  SplitImportResultDto importResult = const SplitImportResultDto(created: 1);
  Object? splitLibraryFailure;
  final List<SplitSourceCreateDto> addSplitSourceCalls = [];
  final List<String> syncSplitSourceCalls = [];
  final List<(String, SplitSourceUpdateDto)> updateSplitSourceCalls = [];
  final List<String> deleteSplitSourceCalls = [];
  final List<(String, String, bool)> splitFolderCalls = [];
  final List<Map<String, dynamic>> importSplitConfigsCalls = [];
  int exportSplitConfigsCallCount = 0;

  Future<T> _library<T>(T Function() value) {
    final failure = splitLibraryFailure;
    if (failure != null) return Future.error(failure);
    return Future.value(value());
  }

  SplitSourceDto? _replaceSource(String id, SplitSourceDto Function(SplitSourceDto) change) {
    SplitSourceDto? changed;
    splitSources = SplitSourceListDto(
      canAdd: splitSources.canAdd,
      sources: [
        for (final source in splitSources.sources)
          if (source.id == id) changed = change(source) else source,
      ],
    );
    return changed;
  }

  @override
  Future<SplitSourceListDto> listSplitSources({required String baseUrl, required String token}) =>
      _library(() => splitSources);

  @override
  Future<SplitSourceSyncDto> addSplitSource({
    required String baseUrl,
    required String token,
    required SplitSourceCreateDto request,
  }) => _library(() {
    addSplitSourceCalls.add(request);
    return syncResult;
  });

  @override
  Future<SplitSourceDto?> updateSplitSource({
    required String baseUrl,
    required String token,
    required String sourceId,
    required SplitSourceUpdateDto update,
  }) => _library(() {
    updateSplitSourceCalls.add((sourceId, update));
    return _replaceSource(
      sourceId,
      (s) => SplitSourceDto(
        id: s.id,
        name: update.name ?? s.name,
        url: s.url,
        ref: update.ref ?? s.ref,
        path: update.path ?? s.path,
        enabled: update.enabled ?? s.enabled,
        isDefault: s.isDefault,
        hasToken: update.clearToken ? false : (update.token != null || s.hasToken),
        lastSyncedAt: s.lastSyncedAt,
        lastError: s.lastError,
        warnings: s.warnings,
        folders: s.folders,
      ),
    );
  });

  @override
  Future<void> deleteSplitSource({
    required String baseUrl,
    required String token,
    required String sourceId,
  }) => _library(() {
    deleteSplitSourceCalls.add(sourceId);
    splitSources = SplitSourceListDto(
      canAdd: splitSources.canAdd,
      sources: [
        for (final s in splitSources.sources)
          if (s.id != sourceId) s,
      ],
    );
  });

  @override
  Future<SplitSourceSyncDto> syncSplitSource({
    required String baseUrl,
    required String token,
    required String sourceId,
  }) => _library(() {
    syncSplitSourceCalls.add(sourceId);
    return syncResult;
  });

  @override
  Future<SplitSourceDto?> setSplitFolderEnabled({
    required String baseUrl,
    required String token,
    required String sourceId,
    required String folderId,
    required bool enabled,
  }) => _library(() {
    splitFolderCalls.add((sourceId, folderId, enabled));
    return _replaceSource(
      sourceId,
      (s) => SplitSourceDto(
        id: s.id,
        name: s.name,
        url: s.url,
        ref: s.ref,
        path: s.path,
        enabled: s.enabled,
        isDefault: s.isDefault,
        hasToken: s.hasToken,
        lastSyncedAt: s.lastSyncedAt,
        lastError: s.lastError,
        warnings: s.warnings,
        folders: [
          for (final f in s.folders)
            if (f.id == folderId)
              SplitSourceFolderDto(
                id: f.id,
                name: f.name,
                description: f.description,
                enabled: enabled,
                templateCount: f.templateCount,
              )
            else
              f,
        ],
      ),
    );
  });

  @override
  Future<String> exportSplitConfigs({required String baseUrl, required String token}) =>
      _library(() {
        exportSplitConfigsCallCount++;
        return exportJson;
      });

  @override
  Future<SplitImportResultDto> importSplitConfigs({
    required String baseUrl,
    required String token,
    required Map<String, dynamic> document,
  }) => _library(() {
    importSplitConfigsCalls.add(document);
    return importResult;
  });

  // --- live tracking (issue #130) ------------------------------------------
  // A tiny in-memory server: it stores points per client activity id and
  // answers with next_index exactly like the real one (a retry is a no-op, a
  // gap reports where to resend from), so LiveUploadService tests exercise
  // the real protocol. Set [liveFailure] to make every live call throw.

  final Map<String, int> liveStoredPoints = {};
  final Map<String, String> liveStates = {};
  final List<LivePointsRequestDto> livePointCalls = [];
  final List<LiveSessionRequestDto> livePutCalls = [];
  final List<String> liveDeleteCalls = [];
  final List<LiveSharingRequestDto> liveSharingCalls = [];
  final Set<String> closedLiveSessions = {};

  /// Every call made to a live/sharing endpoint, by name, in order — for
  /// asserting that a queued sharing change goes before any points.
  final List<String> liveCallLog = [];

  ApiException? liveFailure;

  List<UserDirectoryEntryDto> users = const [
    UserDirectoryEntryDto(id: 'u-ann', displayName: 'Ann'),
    UserDirectoryEntryDto(id: 'u-bob', displayName: 'Bob'),
  ];
  MySharesDto myShares = const MySharesDto(liveSharingPaused: false, shares: []);

  void _liveCall(String name) {
    liveCallLog.add(name);
    final failure = liveFailure;
    if (failure != null) throw failure;
  }

  @override
  Future<LiveSessionStateDto> putLiveSession({
    required String baseUrl,
    required String token,
    required String clientActivityId,
    required LiveSessionRequestDto request,
  }) async {
    _liveCall('putLiveSession');
    if (closedLiveSessions.contains(clientActivityId)) {
      throw const ApiRejectedException('closed', statusCode: 410);
    }
    livePutCalls.add(request);
    final stored = liveStoredPoints.putIfAbsent(clientActivityId, () => 0);
    return LiveSessionStateDto(nextIndex: stored, state: liveStates[clientActivityId] ?? 'active');
  }

  @override
  Future<LiveSessionStateDto> postLivePoints({
    required String baseUrl,
    required String token,
    required String clientActivityId,
    required LivePointsRequestDto request,
  }) async {
    _liveCall('postLivePoints');
    if (closedLiveSessions.contains(clientActivityId)) {
      throw const ApiRejectedException('closed', statusCode: 410);
    }
    final stored = liveStoredPoints[clientActivityId];
    if (stored == null) throw const ApiRejectedException('no session', statusCode: 404);
    livePointCalls.add(request);
    if (request.fromIndex > stored) {
      return LiveSessionStateDto(nextIndex: stored, state: 'active');
    }
    final end = request.fromIndex + request.points.length;
    liveStoredPoints[clientActivityId] = end > stored ? end : stored;
    liveStates[clientActivityId] = request.state;
    return LiveSessionStateDto(
      nextIndex: liveStoredPoints[clientActivityId]!,
      state: request.state,
    );
  }

  @override
  Future<void> deleteLiveSession({
    required String baseUrl,
    required String token,
    required String clientActivityId,
  }) async {
    _liveCall('deleteLiveSession');
    liveDeleteCalls.add(clientActivityId);
    liveStoredPoints.remove(clientActivityId);
  }

  @override
  Future<List<UserDirectoryEntryDto>> listUsers({
    required String baseUrl,
    required String token,
  }) async {
    _liveCall('listUsers');
    return users;
  }

  @override
  Future<MySharesDto> getMyShares({required String baseUrl, required String token}) async {
    _liveCall('getMyShares');
    return myShares;
  }

  @override
  Future<MySharesDto> putLiveSharing({
    required String baseUrl,
    required String token,
    required LiveSharingRequestDto request,
  }) async {
    _liveCall('putLiveSharing');
    liveSharingCalls.add(request);
    final byId = {for (final user in users) user.id: user.displayName};
    myShares = MySharesDto(
      liveSharingPaused: request.liveSharingPaused,
      shares: [
        for (final id in request.liveViewerIds)
          ShareDto(
            viewerId: id,
            displayName: byId[id] ?? id,
            canViewLive: true,
            canViewHistory: false,
          ),
      ],
    );
    return myShares;
  }

  /// What `/me/settings` holds (issue #245). [settingsFailure], when set, is
  /// thrown by both settings calls instead.
  UserSettingsDto mySettings = const UserSettingsDto();
  ApiException? settingsFailure;
  final List<Map<String, dynamic>> settingsPatches = [];
  int getMySettingsCallCount = 0;

  /// The max HR of each patch that carried one, in order.
  List<int?> get maxHeartRatePatches => [
    for (final p in settingsPatches)
      if (p.containsKey('max_hr_bpm')) p['max_hr_bpm'] as int?,
  ];

  @override
  Future<UserSettingsDto> getMySettings({required String baseUrl, required String token}) async {
    getMySettingsCallCount++;
    final failure = settingsFailure;
    if (failure != null) throw failure;
    return mySettings;
  }

  @override
  Future<UserSettingsDto> patchMySettings({
    required String baseUrl,
    required String token,
    required UserSettingsPatchDto patch,
  }) async {
    final failure = settingsFailure;
    if (failure != null) throw failure;
    settingsPatches.add(patch.toJson());
    mySettings = UserSettingsDto(
      maxHrBpm: patch.hasMaxHr ? patch.maxHrBpm : mySettings.maxHrBpm,
      observedMaxHrBpm: mySettings.observedMaxHrBpm,
      restingHrBpm: patch.hasRestingHr ? patch.restingHrBpm : mySettings.restingHrBpm,
      hrZones: patch.hasZones
          ? (patch.hrZones?.isDefault ?? true ? null : patch.hrZones)
          : mySettings.hrZones,
    );
    return mySettings;
  }

  /// What `/me/longest-activity` returns (issue #227). [longestActivityFailure],
  /// when set, is thrown instead.
  LongestActivityDto longestActivity = const LongestActivityDto();
  ApiException? longestActivityFailure;
  int getLongestActivityCallCount = 0;

  @override
  Future<LongestActivityDto> getLongestActivity({
    required String baseUrl,
    required String token,
    String activityType = 'running',
    int days = 30,
  }) async {
    getLongestActivityCallCount++;
    final failure = longestActivityFailure;
    if (failure != null) throw failure;
    return longestActivity;
  }

  // --- training plans (issue #312) ------------------------------------------

  /// What `GET /training-plans` returns, as JSON. [trainingPlanFailure], when
  /// set, is thrown by every training plan call instead.
  Map<String, dynamic> trainingPlansJson = const {'training_plans': []};
  ApiException? trainingPlanFailure;
  int listTrainingPlansCallCount = 0;

  /// Thrown by [putTrainingPlanCompletion]/[deleteTrainingPlanCompletion]
  /// only, when set: a queue replay's failure.
  ApiException? completionFailure;

  /// When set, [putTrainingPlanCompletion] waits on it before answering:
  /// a tick still on its way to the server.
  Future<void>? completionGate;

  final List<(String attemptId, String uid, TrainingPlanCompletionRequestDto request)>
  completionPuts = [];
  final List<(String attemptId, String uid)> completionDeletes = [];
  final List<TrainingPlanSaveRequestDto> createdTrainingPlans = [];
  final List<(String planId, TrainingPlanSaveRequestDto request)> updatedTrainingPlans = [];
  final List<String> deletedTrainingPlans = [];
  final List<String> copiedTrainingPlans = [];
  final List<String> startedAttempts = [];
  final List<String> abandonedAttempts = [];
  final List<(String attemptId, String stepId, String activityId)> toleranceChecks = [];
  TrainingPlanToleranceCheckDto toleranceCheckResult = const TrainingPlanToleranceCheckDto(
    verdict: null,
  );

  void _trainingPlanFailure() {
    final failure = trainingPlanFailure;
    if (failure != null) throw failure;
  }

  List<TrainingPlan> get _plans => TrainingPlanJson.listFromJson(trainingPlansJson);

  /// The attempt and its plan's steps, from [trainingPlansJson].
  (TrainingPlanAttempt, List<TrainingPlanStep>) _attempt(String attemptId) {
    for (final plan in _plans) {
      final attempt = plan.activeAttempt;
      if (attempt != null && attempt.id == attemptId) return (attempt, plan.steps);
    }
    throw const ApiRejectedException('Not found', statusCode: 404, errorBody: {'code': 'not_found'});
  }

  @override
  Future<TrainingPlanListDto> listTrainingPlans({
    required String baseUrl,
    required String token,
  }) async {
    listTrainingPlansCallCount++;
    _trainingPlanFailure();
    return TrainingPlanListDto.fromJson(trainingPlansJson);
  }

  @override
  Future<TrainingPlan> createTrainingPlan({
    required String baseUrl,
    required String token,
    required TrainingPlanSaveRequestDto request,
  }) async {
    _trainingPlanFailure();
    createdTrainingPlans.add(request);
    return TrainingPlan(id: 'tp-new', uid: 'tp-new', name: request.name, steps: const []);
  }

  @override
  Future<TrainingPlan> updateTrainingPlan({
    required String baseUrl,
    required String token,
    required String planId,
    required TrainingPlanSaveRequestDto request,
  }) async {
    _trainingPlanFailure();
    updatedTrainingPlans.add((planId, request));
    return TrainingPlan(id: planId, uid: planId, name: request.name, steps: const []);
  }

  @override
  Future<void> deleteTrainingPlan({
    required String baseUrl,
    required String token,
    required String planId,
  }) async {
    _trainingPlanFailure();
    deletedTrainingPlans.add(planId);
  }

  @override
  Future<TrainingPlan> copyTrainingPlan({
    required String baseUrl,
    required String token,
    required String planId,
  }) async {
    _trainingPlanFailure();
    copiedTrainingPlans.add(planId);
    final original = _plans.firstWhere((p) => p.id == planId);
    return TrainingPlan(
      id: 'tp-copy',
      uid: 'tp-copy',
      name: original.name,
      description: original.description,
      steps: original.steps,
    );
  }

  List<TrainingPlanAttempt> trainingPlanAttempts = const [];

  @override
  Future<List<TrainingPlanAttempt>> listTrainingPlanAttempts({
    required String baseUrl,
    required String token,
    required String planId,
  }) async {
    _trainingPlanFailure();
    return trainingPlanAttempts;
  }

  @override
  Future<TrainingPlanAttempt> startTrainingPlanAttempt({
    required String baseUrl,
    required String token,
    required String planId,
    String? uid,
  }) async {
    _trainingPlanFailure();
    startedAttempts.add(planId);
    return TrainingPlanAttempt(
      id: 'att-$planId',
      uid: uid ?? 'att-$planId',
      trainingPlanId: planId,
      status: AttemptStatus.active,
      startedAt: DateTime.utc(2026, 12, 14),
    );
  }

  @override
  Future<TrainingPlanAttempt> abandonTrainingPlanAttempt({
    required String baseUrl,
    required String token,
    required String attemptId,
  }) async {
    _trainingPlanFailure();
    abandonedAttempts.add(attemptId);
    final (attempt, _) = _attempt(attemptId);
    return attempt.copyWith(status: AttemptStatus.abandoned);
  }

  @override
  Future<TrainingPlanAttempt> putTrainingPlanCompletion({
    required String baseUrl,
    required String token,
    required String attemptId,
    required String uid,
    required TrainingPlanCompletionRequestDto request,
  }) async {
    _trainingPlanFailure();
    final gate = completionGate;
    if (gate != null) await gate;
    final failure = completionFailure;
    if (failure != null) throw failure;
    completionPuts.add((attemptId, uid, request));
    final (attempt, steps) = _attempt(attemptId);
    final step = steps.firstWhere((s) => s.id == request.stepId);
    final put = PendingTickPut(
      uid: uid,
      attemptId: attemptId,
      trainingPlanId: attempt.trainingPlanId,
      stepId: request.stepId,
      repeat: request.repeat ?? defaultRepeat(step, attempt.completions),
      completedAt: request.completedAt ?? DateTime.utc(2026, 12, 14),
      activityId: request.activityId,
    );
    final updated = withPendingTicks(attempt, steps, [put]);
    return updated.copyWith(
      completions: [
        for (final c in updated.completions)
          TrainingPlanCompletion(
            id: c.id ?? 'c-${c.uid}',
            uid: c.uid,
            stepId: c.stepId,
            repeat: c.repeat,
            completedAt: c.completedAt,
            activityId: c.activityId,
            tolerance: c.tolerance,
            toleranceRatio: c.toleranceRatio,
            counted: c.counted,
          ),
      ],
    );
  }

  @override
  Future<TrainingPlanAttempt> deleteTrainingPlanCompletion({
    required String baseUrl,
    required String token,
    required String attemptId,
    required String uid,
  }) async {
    _trainingPlanFailure();
    final failure = completionFailure;
    if (failure != null) throw failure;
    completionDeletes.add((attemptId, uid));
    final (attempt, steps) = _attempt(attemptId);
    return withPendingTicks(attempt, steps, [
      PendingTickDelete(uid: uid, attemptId: attemptId, trainingPlanId: attempt.trainingPlanId),
    ]);
  }

  @override
  Future<TrainingPlanToleranceCheckDto> checkTrainingPlanTolerance({
    required String baseUrl,
    required String token,
    required String attemptId,
    required String stepId,
    required String activityId,
  }) async {
    _trainingPlanFailure();
    toleranceChecks.add((attemptId, stepId, activityId));
    return toleranceCheckResult;
  }
}
