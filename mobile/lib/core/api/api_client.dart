import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/run_summary.dart';
import '../../domain/training_plans/training_plan.dart';
import '../version/api_compat.dart';
import '../version/app_version.dart';
import 'cert_trust_store.dart';
import 'dto/activity_list_item_dto.dart';
import 'dto/analysis_dto.dart';
import 'dto/live_dto.dart';
import 'dto/login_response_dto.dart';
import 'dto/longest_activity_dto.dart';
import 'dto/run_dto.dart';
import 'dto/server_info_dto.dart';
import 'dto/split_config_dto.dart';
import 'dto/split_source_dto.dart';
import 'dto/training_plan_dto.dart';
import 'dto/user_dto.dart';
import 'dto/user_settings_dto.dart';
import 'http_api_client.dart';

/// Shared with [apiClientProvider] so a certificate the user trusts from
/// the Settings screen's trust-on-first-use dialog is picked up by the same
/// [HttpApiClient] used for every other request, not a second store that
/// never sees the write.
final certTrustStoreProvider = Provider<CertTrustStore>((ref) => CertTrustStore());

final apiClientProvider = Provider<ApiClient>(
  (ref) => HttpApiClient(
    certTrustStore: ref.read(certTrustStoreProvider),
    appVersion: () async => (await ref.read(appVersionProvider.future)).full,
  ),
);

/// The server's `/api/v1` surface this app needs (docs/WEB-PLAN.md §5.2).
/// `baseUrl` and `token` are passed per call rather than fixed at
/// construction, so a server URL or credential change (Settings) takes
/// effect on the very next call without rebuilding the client, and so
/// SyncService/AuthService stay the only things that need to know current
/// values. Every method throws an [ApiException] subtype on failure —
/// callers never need to inspect a raw status code.
abstract class ApiClient {
  Future<LoginResponseDto> login({
    required String baseUrl,
    required String email,
    required String password,
    required String deviceName,
  });

  Future<void> logout({required String baseUrl, required String token});

  Future<UserDto> me({required String baseUrl, required String token});

  /// The server's release version and API level (docs/VERSIONING.md §1).
  /// A server that predates the endpoint (≤ v1.2.4) returns
  /// [ServerInfoDto.legacy] — a 404 here is an answer, not an error.
  Future<ServerInfoDto> getServerInfo({required String baseUrl, required String token});

  /// Idempotent on the summary's `clientRunId` — a retried upload after a
  /// timeout returns the same run rather than creating a duplicate.
  /// [serverApiLevel] shapes the payload so an older server never receives
  /// a field it doesn't know (docs/VERSIONING.md §3.1) — pass the level from
  /// [getServerInfo], or [kLegacyServerApiLevel] when it isn't known.
  Future<RunDto> uploadRun({
    required String baseUrl,
    required String token,
    required RunSummary summary,
    required File gpxFile,
    required int serverApiLevel,
  });

  Future<AnalysisDto> getAnalysis({
    required String baseUrl,
    required String token,
    required String serverRunId,
  });

  /// The full activity record — headline stats, tags, split plan, and
  /// analysis — for the activity detail screen (issue #101).
  Future<RunDto> getActivity({
    required String baseUrl,
    required String token,
    required String serverRunId,
  });

  /// One page of the signed-in user's activities, newest first (issue #101).
  /// [cursor] is the previous page's `nextCursor`; omit for the first page.
  Future<ActivityListResponseDto> listActivities({
    required String baseUrl,
    required String token,
    String? cursor,
    int limit = 50,
  });

  /// The signed-in user's saved split configs (issue #126), sorted by name —
  /// fetched fresh on every call, never cached locally (docs/
  /// SPLIT-CONFIGS-PLAN.md O3).
  Future<List<SplitConfigDto>> listSplitConfigs({
    required String baseUrl,
    required String token,
  });

  /// Creates a new saved split config, or — with `overwrite: true` on
  /// [request] — replaces an existing same-named one in place. Throws
  /// [ApiRejectedException] with `statusCode == 409` on a name collision
  /// when not overwriting, so the caller can offer to retry with overwrite.
  Future<SplitConfigDto> saveSplitConfig({
    required String baseUrl,
    required String token,
    required SplitConfigSaveRequestDto request,
  });

  /// Replaces the plan of the saved config [configId] (issue #256; PATCH
  /// has been there since saved configs arrived, so any server). Only
  /// [request]'s plan is sent: the config keeps its name and folder.
  /// Throws [ApiRejectedException] with `statusCode == 404` when the config
  /// no longer exists.
  Future<SplitConfigDto> updateSplitConfigPlan({
    required String baseUrl,
    required String token,
    required String configId,
    required SplitConfigSaveRequestDto request,
  });

  Future<void> deleteSplitConfig({
    required String baseUrl,
    required String token,
    required String configId,
  });

  // --- editable templates (issue #298, API level 12) -----------------------
  // Only for a config whose `customisable` is true, which only a server at
  // ApiLevels.editableTemplates or later sends.

  /// Saves [request]'s plan as the user's customisation of the template
  /// [configId]; its name and folder are kept. Throws
  /// [ApiRejectedException] with `statusCode == 409` when another of the
  /// user's configs already has the template's name, and 404 when it's gone.
  Future<SplitConfigDto> customiseSplitConfig({
    required String baseUrl,
    required String token,
    required String configId,
    required SplitConfigSaveRequestDto request,
  });

  /// Drops the user's changes to the template [configId], back to its repo
  /// original.
  Future<SplitConfigDto> resetSplitConfig({
    required String baseUrl,
    required String token,
    required String configId,
  });

  /// Copies [configId] into a new own config in the default folder: a
  /// template's repo version when [original], else its current one.
  Future<SplitConfigDto> copySplitConfig({
    required String baseUrl,
    required String token,
    required String configId,
    required bool original,
  });

  // --- split library (issue #143, API level 4) -----------------------------
  // Only call these when the server's API level is at least
  // ApiLevels.splitLibrary (docs/VERSIONING.md §3.2).

  /// The user's split template repos with their folders.
  Future<SplitSourceListDto> listSplitSources({required String baseUrl, required String token});

  /// Subscribes to a repo and syncs it. A failed first sync still keeps the
  /// subscription: the result is `ok: false` with the error.
  Future<SplitSourceSyncDto> addSplitSource({
    required String baseUrl,
    required String token,
    required SplitSourceCreateDto request,
  });

  Future<SplitSourceDto?> updateSplitSource({
    required String baseUrl,
    required String token,
    required String sourceId,
    required SplitSourceUpdateDto update,
  });

  Future<void> deleteSplitSource({
    required String baseUrl,
    required String token,
    required String sourceId,
  });

  Future<SplitSourceSyncDto> syncSplitSource({
    required String baseUrl,
    required String token,
    required String sourceId,
  });

  /// Shows or hides one folder's templates everywhere the user signs in.
  Future<SplitSourceDto?> setSplitFolderEnabled({
    required String baseUrl,
    required String token,
    required String sourceId,
    required String folderId,
    required bool enabled,
  });

  /// Every own split config as an export file (JSON text).
  Future<String> exportSplitConfigs({required String baseUrl, required String token});

  /// Imports an export file's decoded JSON into the user's own configs.
  /// Throws [ApiRejectedException] (422) for a file that isn't one.
  Future<SplitImportResultDto> importSplitConfigs({
    required String baseUrl,
    required String token,
    required Map<String, dynamic> document,
  });

  // --- live tracking and sharing (issue #130, API level 2) -----------------
  // Only call these when the server's API level is at least
  // ApiLevels.liveTracking (docs/VERSIONING.md §3.2).

  /// Creates (or updates the metadata of) the caller's live session for
  /// [clientActivityId]. Idempotent. Throws [ApiRejectedException] with
  /// `statusCode == 410` once the session has become an activity.
  Future<LiveSessionStateDto> putLiveSession({
    required String baseUrl,
    required String token,
    required String clientActivityId,
    required LiveSessionRequestDto request,
  });

  /// Uploads a batch of points. A gap (the server expects an earlier index)
  /// is not an error: the returned [LiveSessionStateDto.nextIndex] is where
  /// to resend from. Throws [ApiRejectedException] with `statusCode == 410`
  /// once the session has become an activity (stop uploading), or 404 if the
  /// server has no such session (PUT it again).
  Future<LiveSessionStateDto> postLivePoints({
    required String baseUrl,
    required String token,
    required String clientActivityId,
    required LivePointsRequestDto request,
  });

  /// Deletes a live session for a run discarded on the phone. A session the
  /// server doesn't have (or that's already an activity) is not an error.
  Future<void> deleteLiveSession({
    required String baseUrl,
    required String token,
    required String clientActivityId,
  });

  /// Every other enabled user on the server, by display name.
  Future<List<UserDirectoryEntryDto>> listUsers({
    required String baseUrl,
    required String token,
  });

  Future<MySharesDto> getMyShares({required String baseUrl, required String token});

  /// Sets exactly which users get Live access, and the "Don't live share"
  /// pause. History grants are left alone.
  Future<MySharesDto> putLiveSharing({
    required String baseUrl,
    required String token,
    required LiveSharingRequestDto request,
  });

  /// The caller's settings (API level 6, issue #245): the max heart rate
  /// they set and the highest recorded in the past year. Only call when
  /// `serverApiLevel >= ApiLevels.userSettings`.
  Future<UserSettingsDto> getMySettings({required String baseUrl, required String token});

  /// Changes only the fields [patch] marks as present (a PATCH), so a
  /// setting this app doesn't know about is never touched: max HR from level
  /// 6, resting HR and zones from level 9 (`ApiLevels.heartRateZoneSettings`).
  Future<UserSettingsDto> patchMySettings({
    required String baseUrl,
    required String token,
    required UserSettingsPatchDto patch,
  });

  /// The caller's longest [activityType] activity in the past [days] days
  /// (API level 10, issue #227). Only call when
  /// `serverApiLevel >= ApiLevels.longestActivity`.
  Future<LongestActivityDto> getLongestActivity({
    required String baseUrl,
    required String token,
    String activityType = 'running',
    int days = 30,
  });

  // --- training plans (issue #312, API level 15) ---------------------------
  // Only call these when `serverApiLevel >= ApiLevels.trainingPlans`. Errors
  // a caller acts on are ApiRejectedException with the server's `code` in
  // `errorField('code')`: 409 `attempt_active`, `attempt_abandoned`,
  // `already_counted`, `uid_conflict`, `name_conflict`; 422 `step_removed`,
  // `no_steps`, `invalid_repeat`.

  /// Every training plan with its steps, their run plans and the active
  /// attempt.
  Future<TrainingPlanListDto> listTrainingPlans({required String baseUrl, required String token});

  Future<TrainingPlan> createTrainingPlan({
    required String baseUrl,
    required String token,
    required TrainingPlanSaveRequestDto request,
  });

  /// Replaces name, description and the whole step list (§3.5).
  Future<TrainingPlan> updateTrainingPlan({
    required String baseUrl,
    required String token,
    required String planId,
    required TrainingPlanSaveRequestDto request,
  });

  Future<void> deleteTrainingPlan({
    required String baseUrl,
    required String token,
    required String planId,
  });

  /// A new own plan with the same steps (issue #313). Only call it when
  /// `serverApiLevel >= ApiLevels.trainingPlanLibrary` (the app offers it
  /// for templates, which only those servers send).
  Future<TrainingPlan> copyTrainingPlan({
    required String baseUrl,
    required String token,
    required String planId,
  });

  /// Every attempt, newest first.
  Future<List<TrainingPlanAttempt>> listTrainingPlanAttempts({
    required String baseUrl,
    required String token,
    required String planId,
  });

  /// Starts the plan. The same [uid] again returns that attempt.
  Future<TrainingPlanAttempt> startTrainingPlanAttempt({
    required String baseUrl,
    required String token,
    required String planId,
    String? uid,
  });

  Future<TrainingPlanAttempt> abandonTrainingPlanAttempt({
    required String baseUrl,
    required String token,
    required String attemptId,
  });

  /// Ticks a run; idempotent by [uid]. Returns the whole attempt.
  Future<TrainingPlanAttempt> putTrainingPlanCompletion({
    required String baseUrl,
    required String token,
    required String attemptId,
    required String uid,
    required TrainingPlanCompletionRequestDto request,
  });

  /// Unchecks a tick; one already gone is fine. Returns the whole attempt.
  Future<TrainingPlanAttempt> deleteTrainingPlanCompletion({
    required String baseUrl,
    required String token,
    required String attemptId,
    required String uid,
  });

  Future<TrainingPlanToleranceCheckDto> checkTrainingPlanTolerance({
    required String baseUrl,
    required String token,
    required String attemptId,
    required String stepId,
    required String activityId,
  });
}
