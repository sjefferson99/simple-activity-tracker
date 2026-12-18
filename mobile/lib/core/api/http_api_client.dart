import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../../domain/models/run_summary.dart';
import '../../domain/training_plans/training_plan.dart';
import '../version/api_compat.dart';
import 'api_client.dart';
import 'api_exception.dart';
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
import 'upload_payload.dart';

const _requestTimeout = Duration(seconds: 30);

// Adding or syncing a split repo makes the server download it first (up to
// 20 s on its side), so allow more than an ordinary request.
const _syncTimeout = Duration(seconds: 60);

/// Stamps every request with the app's API level and release version
/// (docs/VERSIONING.md §1). Nothing server-side reads them yet — they exist
/// so a future server can tell old apps apart, which can't be retrofitted
/// onto builds already installed on phones.
class _AppHeadersClient extends http.BaseClient {
  final http.Client _inner;
  final Future<String> Function()? _appVersion;
  String? _cachedAppVersion;

  _AppHeadersClient(this._inner, this._appVersion);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    request.headers['X-App-Api-Level'] = '$kAppApiLevel';
    final loader = _appVersion;
    if (loader != null) {
      try {
        request.headers['X-App-Version'] = _cachedAppVersion ??= await loader();
      } on Object {
        // Informational only — never fail a request over it.
      }
    }
    return _inner.send(request);
  }

  @override
  void close() => _inner.close();
}

/// The outcome of [decideCertificateTrust]: either accept the handshake, or
/// reject it with the [ApiCertificateException] to surface to the caller.
class CertificateTrustDecision {
  final bool trusted;
  final ApiCertificateException? rejection;

  const CertificateTrustDecision.trust() : trusted = true, rejection = null;

  CertificateTrustDecision.reject(this.rejection) : trusted = false;
}

/// Pure trust-on-first-use decision, factored out of
/// [HttpApiClient._acceptCertificate] so it's unit-testable without a real
/// `X509Certificate` (its factory constructor is a VM intrinsic — it can't
/// be built in a plain unit test). Trusts [fingerprint] only if it exactly
/// matches [pinnedFingerprint] for [host]; a `null` pin (never trusted) and
/// a mismatched pin (cert changed since it was trusted) are both rejected,
/// with a message that tells the two cases apart.
CertificateTrustDecision decideCertificateTrust({
  required String fingerprint,
  required String host,
  required String? pinnedFingerprint,
}) {
  if (pinnedFingerprint != null && pinnedFingerprint == fingerprint) {
    return const CertificateTrustDecision.trust();
  }
  return CertificateTrustDecision.reject(
    ApiCertificateException(
      pinnedFingerprint == null
          ? 'The server at $host presented a certificate that isn\'t from a trusted '
                'authority. If this is your own server with a self-signed certificate, '
                'confirm the fingerprint to trust it.'
          : 'The certificate presented by $host has changed and no longer matches the '
                'one you trusted. Confirm the new fingerprint before trusting it again — '
                'this can happen after legitimately regenerating the certificate, or if '
                'something on the network is intercepting the connection.',
      host: host,
      fingerprint: fingerprint,
    ),
  );
}

/// The only file in the app that knows the server's URLs and JSON wire
/// format — everything else talks to [ApiClient]. Wraps every call in the
/// same error mapping (docs/WEB-PLAN.md §6.3): network/timeout/5xx/429 are
/// retryable, 401 is unauthorized, other 4xx are permanent rejections.
///
/// Certificate trust: the default [http.Client] uses the platform trust
/// store, which rejects a self-signed certificate (e.g.
/// deploy/standalone-tls/) outright. This class instead builds its own
/// `dart:io` [HttpClient] with a `badCertificateCallback` that consults
/// [CertTrustStore] — untrusted-but-pinned-for-this-host certs are accepted,
/// anything else throws [ApiCertificateException] with the cert's
/// fingerprint so the UI can offer trust-on-first-use. This never weakens
/// validation for a certificate the platform already trusts (a real CA-
/// issued cert) — the callback only runs when the platform already rejected it.
class HttpApiClient implements ApiClient {
  late final http.Client _client;
  final CertTrustStore _certTrustStore;

  /// Whether this instance built its own cert-checking [IOClient] (true) or
  /// was handed a [client] by the caller (false, e.g. `MockClient` in
  /// tests). Only the former can ever invoke `badCertificateCallback`, so
  /// `_send` skips warming [_certTrustStore] entirely otherwise — avoids
  /// touching the secure-storage platform channel from plain unit tests
  /// that inject a fake transport and never exercise TLS at all.
  final bool _checksCertificates;

  /// Set by `badCertificateCallback` (which must be synchronous, so it
  /// can't await the async [CertTrustStore] read itself) whenever it
  /// rejects a handshake — `_send`'s SocketException handler, which runs
  /// right after the failed call, reads it to throw a specific
  /// [ApiCertificateException] instead of a generic [ApiNetworkException].
  /// At most one handshake is ever in flight per `_send` call, so a single
  /// field is enough — it's cleared at the start of every `_send`.
  ApiCertificateException? _lastCertRejection;

  /// [appVersion] supplies the `X-App-Version` header value (the provider
  /// reads it from the platform); left null, only `X-App-Api-Level` is sent.
  HttpApiClient({
    http.Client? client,
    CertTrustStore? certTrustStore,
    Future<String> Function()? appVersion,
  }) : _certTrustStore = certTrustStore ?? CertTrustStore(),
       _checksCertificates = client == null {
    final http.Client transport;
    if (client != null) {
      transport = client;
    } else {
      final ioClient = HttpClient()..badCertificateCallback = _acceptCertificate;
      transport = IOClient(ioClient);
    }
    _client = _AppHeadersClient(transport, appVersion);
  }

  /// Must run synchronously (the platform API gives no async hook here), so
  /// it only computes the fingerprint and delegates the accept/reject
  /// decision to [decideCertificateTrust], which is pure and separately
  /// unit-testable — `X509Certificate` itself can't be constructed in a
  /// plain unit test.
  bool _acceptCertificate(X509Certificate cert, String host, int port) {
    final decision = decideCertificateTrust(
      fingerprint: sha256.convert(cert.der).toString(),
      host: host,
      pinnedFingerprint: _certTrustStore.pinnedFingerprintSync(host),
    );
    _lastCertRejection = decision.rejection;
    return decision.trusted;
  }

  Uri _uri(String baseUrl, String path) => Uri.parse('$baseUrl$path');

  Map<String, String> _authHeaders(String token) => {
    'Authorization': 'Bearer $token',
  };

  @override
  Future<LoginResponseDto> login({
    required String baseUrl,
    required String email,
    required String password,
    required String deviceName,
  }) async {
    final response = await _send(
      () => _client
          .post(
            _uri(baseUrl, '/api/v1/auth/login'),
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode({
              'email': email,
              'password': password,
              'device_name': deviceName,
            }),
          )
          .timeout(_requestTimeout),
    );
    return LoginResponseDto.fromJson(_decodeJson(response));
  }

  @override
  Future<void> logout({required String baseUrl, required String token}) async {
    await _send(
      () => _client
          .post(
            _uri(baseUrl, '/api/v1/auth/logout'),
            headers: _authHeaders(token),
          )
          .timeout(_requestTimeout),
    );
  }

  @override
  Future<UserDto> me({required String baseUrl, required String token}) async {
    final response = await _send(
      () => _client
          .get(_uri(baseUrl, '/api/v1/me'), headers: _authHeaders(token))
          .timeout(_requestTimeout),
    );
    return UserDto.fromJson(_decodeJson(response));
  }

  @override
  Future<ServerInfoDto> getServerInfo({
    required String baseUrl,
    required String token,
  }) async {
    try {
      final response = await _send(
        () => _client
            .get(_uri(baseUrl, '/api/v1/server-info'), headers: _authHeaders(token))
            .timeout(_requestTimeout),
      );
      return ServerInfoDto.fromJson(_decodeJson(response));
    } on ApiRejectedException catch (e) {
      // Servers up to v1.2.4 have no such endpoint — that's API level 0,
      // not a failure (docs/VERSIONING.md §2).
      if (e.statusCode == 404) return ServerInfoDto.legacy;
      rethrow;
    }
  }

  @override
  Future<RunDto> uploadRun({
    required String baseUrl,
    required String token,
    required RunSummary summary,
    required File gpxFile,
    required int serverApiLevel,
  }) async {
    final summaryJson = buildUploadSummaryJson(summary, serverApiLevel: serverApiLevel);
    final response = await _send(() async {
      final request =
          http.MultipartRequest('POST', _uri(baseUrl, '/api/v1/activities'))
            ..headers.addAll(_authHeaders(token))
            ..fields['summary'] = jsonEncode(summaryJson)
            ..files.add(await http.MultipartFile.fromPath('gpx', gpxFile.path));
      final streamed = await _client.send(request).timeout(_requestTimeout);
      // send() completes once the headers arrive; a body that then stalls
      // would otherwise hang the sync pass (and every retry queued behind it).
      return http.Response.fromStream(streamed).timeout(_requestTimeout);
    });
    return RunDto.fromJson(_decodeJson(response));
  }

  @override
  Future<AnalysisDto> getAnalysis({
    required String baseUrl,
    required String token,
    required String serverRunId,
  }) async {
    final response = await _send(
      () => _client
          .get(
            _uri(baseUrl, '/api/v1/activities/$serverRunId/analysis'),
            headers: _authHeaders(token),
          )
          .timeout(_requestTimeout),
    );
    return AnalysisDto.fromJson(_decodeJson(response));
  }

  @override
  Future<RunDto> getActivity({
    required String baseUrl,
    required String token,
    required String serverRunId,
  }) async {
    final response = await _send(
      () => _client
          .get(
            _uri(baseUrl, '/api/v1/activities/$serverRunId'),
            headers: _authHeaders(token),
          )
          .timeout(_requestTimeout),
    );
    return RunDto.fromJson(_decodeJson(response));
  }

  @override
  Future<ActivityListResponseDto> listActivities({
    required String baseUrl,
    required String token,
    String? cursor,
    int limit = 50,
  }) async {
    final query = <String, String>{'limit': '$limit'};
    if (cursor != null) query['cursor'] = cursor;
    final response = await _send(
      () => _client
          .get(
            _uri(baseUrl, '/api/v1/activities').replace(queryParameters: query),
            headers: _authHeaders(token),
          )
          .timeout(_requestTimeout),
    );
    return ActivityListResponseDto.fromJson(_decodeJson(response));
  }

  @override
  Future<List<SplitConfigDto>> listSplitConfigs({
    required String baseUrl,
    required String token,
  }) async {
    final response = await _send(
      () => _client
          .get(_uri(baseUrl, '/api/v1/split-configs'), headers: _authHeaders(token))
          .timeout(_requestTimeout),
    );
    final body = _decodeJson(response);
    return (body['configs'] as List<dynamic>)
        .map((item) => SplitConfigDto.fromJson(item as Map<String, dynamic>))
        .toList();
  }

  @override
  Future<SplitConfigDto> saveSplitConfig({
    required String baseUrl,
    required String token,
    required SplitConfigSaveRequestDto request,
  }) async {
    final response = await _send(
      () => _client
          .post(
            _uri(baseUrl, '/api/v1/split-configs'),
            headers: {..._authHeaders(token), 'Content-Type': 'application/json'},
            body: jsonEncode(request.toJson()),
          )
          .timeout(_requestTimeout),
    );
    return SplitConfigDto.fromJson(_decodeJson(response));
  }

  @override
  Future<SplitConfigDto> updateSplitConfigPlan({
    required String baseUrl,
    required String token,
    required String configId,
    required SplitConfigSaveRequestDto request,
  }) async {
    final response = await _send(
      () => _client
          .patch(
            _uri(baseUrl, '/api/v1/split-configs/${Uri.encodeComponent(configId)}'),
            headers: {..._authHeaders(token), 'Content-Type': 'application/json'},
            body: jsonEncode(request.toPlanPatchJson()),
          )
          .timeout(_requestTimeout),
    );
    return SplitConfigDto.fromJson(_decodeJson(response));
  }

  @override
  Future<void> deleteSplitConfig({
    required String baseUrl,
    required String token,
    required String configId,
  }) async {
    await _send(
      () => _client
          .delete(
            _uri(baseUrl, '/api/v1/split-configs/$configId'),
            headers: _authHeaders(token),
          )
          .timeout(_requestTimeout),
    );
  }

  @override
  Future<SplitConfigDto> customiseSplitConfig({
    required String baseUrl,
    required String token,
    required String configId,
    required SplitConfigSaveRequestDto request,
  }) async {
    final response = await _send(
      () => _client
          .patch(
            _uri(
              baseUrl,
              '/api/v1/split-configs/${Uri.encodeComponent(configId)}/customisation',
            ),
            headers: _jsonHeaders(token),
            body: jsonEncode(request.toPlanPatchJson()),
          )
          .timeout(_requestTimeout),
    );
    return SplitConfigDto.fromJson(_decodeJson(response));
  }

  @override
  Future<SplitConfigDto> resetSplitConfig({
    required String baseUrl,
    required String token,
    required String configId,
  }) async {
    final response = await _send(
      () => _client
          .delete(
            _uri(
              baseUrl,
              '/api/v1/split-configs/${Uri.encodeComponent(configId)}/customisation',
            ),
            headers: _authHeaders(token),
          )
          .timeout(_requestTimeout),
    );
    return SplitConfigDto.fromJson(_decodeJson(response));
  }

  @override
  Future<SplitConfigDto> copySplitConfig({
    required String baseUrl,
    required String token,
    required String configId,
    required bool original,
  }) async {
    final response = await _send(
      () => _client
          .post(
            _uri(baseUrl, '/api/v1/split-configs/${Uri.encodeComponent(configId)}/copy'),
            headers: _jsonHeaders(token),
            body: jsonEncode({'version': original ? 'original' : 'current'}),
          )
          .timeout(_requestTimeout),
    );
    return SplitConfigDto.fromJson(_decodeJson(response));
  }

  Map<String, String> _jsonHeaders(String token) => {
    ..._authHeaders(token),
    'Content-Type': 'application/json',
  };

  @override
  Future<SplitSourceListDto> listSplitSources({
    required String baseUrl,
    required String token,
  }) async {
    final response = await _send(
      () => _client
          .get(_uri(baseUrl, '/api/v1/split-sources'), headers: _authHeaders(token))
          .timeout(_requestTimeout),
    );
    return SplitSourceListDto.fromJson(_decodeJson(response));
  }

  @override
  Future<SplitSourceSyncDto> addSplitSource({
    required String baseUrl,
    required String token,
    required SplitSourceCreateDto request,
  }) async {
    final response = await _send(
      () => _client
          .post(
            _uri(baseUrl, '/api/v1/split-sources'),
            headers: _jsonHeaders(token),
            body: jsonEncode(request.toJson()),
          )
          .timeout(_syncTimeout),
    );
    return SplitSourceSyncDto.fromJson(_decodeJson(response));
  }

  @override
  Future<SplitSourceDto?> updateSplitSource({
    required String baseUrl,
    required String token,
    required String sourceId,
    required SplitSourceUpdateDto update,
  }) async {
    final response = await _send(
      () => _client
          .patch(
            _uri(baseUrl, '/api/v1/split-sources/${Uri.encodeComponent(sourceId)}'),
            headers: _jsonHeaders(token),
            body: jsonEncode(update.toJson()),
          )
          .timeout(_requestTimeout),
    );
    return SplitSourceDto.fromJson(_decodeJson(response));
  }

  @override
  Future<void> deleteSplitSource({
    required String baseUrl,
    required String token,
    required String sourceId,
  }) async {
    await _send(
      () => _client
          .delete(
            _uri(baseUrl, '/api/v1/split-sources/${Uri.encodeComponent(sourceId)}'),
            headers: _authHeaders(token),
          )
          .timeout(_requestTimeout),
    );
  }

  @override
  Future<SplitSourceSyncDto> syncSplitSource({
    required String baseUrl,
    required String token,
    required String sourceId,
  }) async {
    final response = await _send(
      () => _client
          .post(
            _uri(baseUrl, '/api/v1/split-sources/${Uri.encodeComponent(sourceId)}/sync'),
            headers: _authHeaders(token),
          )
          .timeout(_syncTimeout),
    );
    return SplitSourceSyncDto.fromJson(_decodeJson(response));
  }

  @override
  Future<SplitSourceDto?> setSplitFolderEnabled({
    required String baseUrl,
    required String token,
    required String sourceId,
    required String folderId,
    required bool enabled,
  }) async {
    final response = await _send(
      () => _client
          .patch(
            _uri(
              baseUrl,
              '/api/v1/split-sources/${Uri.encodeComponent(sourceId)}'
              '/folders/${Uri.encodeComponent(folderId)}',
            ),
            headers: _jsonHeaders(token),
            body: jsonEncode({'enabled': enabled}),
          )
          .timeout(_requestTimeout),
    );
    return SplitSourceDto.fromJson(_decodeJson(response));
  }

  @override
  Future<String> exportSplitConfigs({required String baseUrl, required String token}) async {
    final response = await _send(
      () => _client
          .get(_uri(baseUrl, '/api/v1/split-configs/export'), headers: _authHeaders(token))
          .timeout(_requestTimeout),
    );
    return utf8.decode(response.bodyBytes);
  }

  @override
  Future<SplitImportResultDto> importSplitConfigs({
    required String baseUrl,
    required String token,
    required Map<String, dynamic> document,
  }) async {
    final response = await _send(
      () => _client
          .post(
            _uri(baseUrl, '/api/v1/split-configs/import'),
            headers: _jsonHeaders(token),
            body: jsonEncode(document),
          )
          .timeout(_requestTimeout),
    );
    return SplitImportResultDto.fromJson(_decodeJson(response));
  }

  @override
  Future<LiveSessionStateDto> putLiveSession({
    required String baseUrl,
    required String token,
    required String clientActivityId,
    required LiveSessionRequestDto request,
  }) async {
    final response = await _send(
      () => _client
          .put(
            _uri(baseUrl, '/api/v1/live/$clientActivityId'),
            headers: {..._authHeaders(token), 'Content-Type': 'application/json'},
            body: jsonEncode(request.toJson()),
          )
          .timeout(_requestTimeout),
    );
    return LiveSessionStateDto.fromJson(_decodeJson(response));
  }

  @override
  Future<LiveSessionStateDto> postLivePoints({
    required String baseUrl,
    required String token,
    required String clientActivityId,
    required LivePointsRequestDto request,
  }) async {
    try {
      final response = await _send(
        () => _client
            .post(
              _uri(baseUrl, '/api/v1/live/$clientActivityId/points'),
              headers: {..._authHeaders(token), 'Content-Type': 'application/json'},
              body: jsonEncode(request.toJson()),
            )
            .timeout(_requestTimeout),
      );
      return LiveSessionStateDto.fromJson(_decodeJson(response));
    } on ApiRejectedException catch (e) {
      // 409 = a gap: the server expects points from an earlier index and
      // says which in error.next_index. That's an answer, not a failure.
      final nextIndex = e.statusCode == 409 ? e.errorField('next_index') : null;
      if (nextIndex is int) return LiveSessionStateDto(nextIndex: nextIndex, state: 'active');
      rethrow;
    }
  }

  @override
  Future<void> deleteLiveSession({
    required String baseUrl,
    required String token,
    required String clientActivityId,
  }) async {
    try {
      await _send(
        () => _client
            .delete(
              _uri(baseUrl, '/api/v1/live/$clientActivityId'),
              headers: _authHeaders(token),
            )
            .timeout(_requestTimeout),
      );
    } on ApiRejectedException catch (e) {
      if (e.statusCode != 404) rethrow;
    }
  }

  @override
  Future<List<UserDirectoryEntryDto>> listUsers({
    required String baseUrl,
    required String token,
  }) async {
    final response = await _send(
      () => _client
          .get(_uri(baseUrl, '/api/v1/users'), headers: _authHeaders(token))
          .timeout(_requestTimeout),
    );
    return UserDirectoryEntryDto.listFromJson(_decodeJson(response));
  }

  @override
  Future<MySharesDto> getMyShares({required String baseUrl, required String token}) async {
    final response = await _send(
      () => _client
          .get(_uri(baseUrl, '/api/v1/me/shares'), headers: _authHeaders(token))
          .timeout(_requestTimeout),
    );
    return MySharesDto.fromJson(_decodeJson(response));
  }

  @override
  Future<MySharesDto> putLiveSharing({
    required String baseUrl,
    required String token,
    required LiveSharingRequestDto request,
  }) async {
    final response = await _send(
      () => _client
          .put(
            _uri(baseUrl, '/api/v1/me/live-sharing'),
            headers: {..._authHeaders(token), 'Content-Type': 'application/json'},
            body: jsonEncode(request.toJson()),
          )
          .timeout(_requestTimeout),
    );
    return MySharesDto.fromJson(_decodeJson(response));
  }

  @override
  Future<UserSettingsDto> getMySettings({required String baseUrl, required String token}) async {
    final response = await _send(
      () => _client
          .get(_uri(baseUrl, '/api/v1/me/settings'), headers: _authHeaders(token))
          .timeout(_requestTimeout),
    );
    return UserSettingsDto.fromJson(_decodeJson(response));
  }

  @override
  Future<UserSettingsDto> patchMySettings({
    required String baseUrl,
    required String token,
    required UserSettingsPatchDto patch,
  }) async {
    final response = await _send(
      () => _client
          .patch(
            _uri(baseUrl, '/api/v1/me/settings'),
            headers: {..._authHeaders(token), 'Content-Type': 'application/json'},
            body: jsonEncode(patch.toJson()),
          )
          .timeout(_requestTimeout),
    );
    return UserSettingsDto.fromJson(_decodeJson(response));
  }

  @override
  Future<LongestActivityDto> getLongestActivity({
    required String baseUrl,
    required String token,
    String activityType = 'running',
    int days = 30,
  }) async {
    final uri = _uri(baseUrl, '/api/v1/me/longest-activity').replace(
      queryParameters: {'activity_type': activityType, 'days': '$days'},
    );
    final response = await _send(
      () => _client.get(uri, headers: _authHeaders(token)).timeout(_requestTimeout),
    );
    return LongestActivityDto.fromJson(_decodeJson(response));
  }

  // --- training plans (issue #312, API level 15) ---------------------------

  String _seg(String value) => Uri.encodeComponent(value);

  /// A plan or attempt the server sent back but this app couldn't read: a
  /// 2xx whose body isn't what the contract says.
  T _required<T>(T? value, String what) {
    if (value == null) {
      throw ApiServerException('The server sent an unreadable $what.', statusCode: 200);
    }
    return value;
  }

  @override
  Future<TrainingPlanListDto> listTrainingPlans({
    required String baseUrl,
    required String token,
  }) async {
    final response = await _send(
      () => _client
          .get(_uri(baseUrl, '/api/v1/training-plans'), headers: _authHeaders(token))
          .timeout(_requestTimeout),
    );
    return TrainingPlanListDto.fromJson(_decodeJson(response));
  }

  @override
  Future<TrainingPlan> createTrainingPlan({
    required String baseUrl,
    required String token,
    required TrainingPlanSaveRequestDto request,
  }) async {
    final response = await _send(
      () => _client
          .post(
            _uri(baseUrl, '/api/v1/training-plans'),
            headers: _jsonHeaders(token),
            body: jsonEncode(request.toJson()),
          )
          .timeout(_requestTimeout),
    );
    return _required(TrainingPlanJson.planFromJson(_decodeJson(response)), 'training plan');
  }

  @override
  Future<TrainingPlan> updateTrainingPlan({
    required String baseUrl,
    required String token,
    required String planId,
    required TrainingPlanSaveRequestDto request,
  }) async {
    final response = await _send(
      () => _client
          .patch(
            _uri(baseUrl, '/api/v1/training-plans/${_seg(planId)}'),
            headers: _jsonHeaders(token),
            body: jsonEncode(request.toJson()),
          )
          .timeout(_requestTimeout),
    );
    return _required(TrainingPlanJson.planFromJson(_decodeJson(response)), 'training plan');
  }

  @override
  Future<void> deleteTrainingPlan({
    required String baseUrl,
    required String token,
    required String planId,
  }) async {
    await _send(
      () => _client
          .delete(
            _uri(baseUrl, '/api/v1/training-plans/${_seg(planId)}'),
            headers: _authHeaders(token),
          )
          .timeout(_requestTimeout),
    );
  }

  @override
  Future<TrainingPlan> copyTrainingPlan({
    required String baseUrl,
    required String token,
    required String planId,
  }) async {
    final response = await _send(
      () => _client
          .post(
            _uri(baseUrl, '/api/v1/training-plans/${_seg(planId)}/copy'),
            headers: _authHeaders(token),
          )
          .timeout(_requestTimeout),
    );
    return _required(TrainingPlanJson.planFromJson(_decodeJson(response)), 'training plan');
  }

  @override
  Future<List<TrainingPlanAttempt>> listTrainingPlanAttempts({
    required String baseUrl,
    required String token,
    required String planId,
  }) async {
    final response = await _send(
      () => _client
          .get(
            _uri(baseUrl, '/api/v1/training-plans/${_seg(planId)}/attempts'),
            headers: _authHeaders(token),
          )
          .timeout(_requestTimeout),
    );
    return TrainingPlanJson.attemptsFromJson(_decodeJson(response));
  }

  @override
  Future<TrainingPlanAttempt> startTrainingPlanAttempt({
    required String baseUrl,
    required String token,
    required String planId,
    String? uid,
  }) async {
    final response = await _send(
      () => _client
          .post(
            _uri(baseUrl, '/api/v1/training-plans/${_seg(planId)}/attempts'),
            headers: _jsonHeaders(token),
            body: jsonEncode({'uid': ?uid}),
          )
          .timeout(_requestTimeout),
    );
    return _required(TrainingPlanJson.attemptFromJson(_decodeJson(response)), 'attempt');
  }

  @override
  Future<TrainingPlanAttempt> abandonTrainingPlanAttempt({
    required String baseUrl,
    required String token,
    required String attemptId,
  }) async {
    final response = await _send(
      () => _client
          .patch(
            _uri(baseUrl, '/api/v1/training-plan-attempts/${_seg(attemptId)}'),
            headers: _jsonHeaders(token),
            body: jsonEncode({'status': 'abandoned'}),
          )
          .timeout(_requestTimeout),
    );
    return _required(TrainingPlanJson.attemptFromJson(_decodeJson(response)), 'attempt');
  }

  @override
  Future<TrainingPlanAttempt> putTrainingPlanCompletion({
    required String baseUrl,
    required String token,
    required String attemptId,
    required String uid,
    required TrainingPlanCompletionRequestDto request,
  }) async {
    final response = await _send(
      () => _client
          .put(
            _uri(
              baseUrl,
              '/api/v1/training-plan-attempts/${_seg(attemptId)}/completions/${_seg(uid)}',
            ),
            headers: _jsonHeaders(token),
            body: jsonEncode(request.toJson()),
          )
          .timeout(_requestTimeout),
    );
    return _required(TrainingPlanJson.attemptFromJson(_decodeJson(response)), 'attempt');
  }

  @override
  Future<TrainingPlanAttempt> deleteTrainingPlanCompletion({
    required String baseUrl,
    required String token,
    required String attemptId,
    required String uid,
  }) async {
    final response = await _send(
      () => _client
          .delete(
            _uri(
              baseUrl,
              '/api/v1/training-plan-attempts/${_seg(attemptId)}/completions/${_seg(uid)}',
            ),
            headers: _authHeaders(token),
          )
          .timeout(_requestTimeout),
    );
    return _required(TrainingPlanJson.attemptFromJson(_decodeJson(response)), 'attempt');
  }

  @override
  Future<TrainingPlanToleranceCheckDto> checkTrainingPlanTolerance({
    required String baseUrl,
    required String token,
    required String attemptId,
    required String stepId,
    required String activityId,
  }) async {
    final response = await _send(
      () => _client
          .post(
            _uri(baseUrl, '/api/v1/training-plan-attempts/${_seg(attemptId)}/tolerance-check'),
            headers: _jsonHeaders(token),
            body: jsonEncode({'step_id': stepId, 'activity_id': activityId}),
          )
          .timeout(_requestTimeout),
    );
    return TrainingPlanJson.toleranceCheckFromJson(_decodeJson(response));
  }

  Map<String, dynamic> _decodeJson(http.Response response) =>
      jsonDecode(response.body) as Map<String, dynamic>;

  /// Runs [call], mapping transport failures and non-2xx statuses onto the
  /// [ApiException] hierarchy. A 202 (analysis still pending) is treated as
  /// success — callers read `status` off the decoded body, not the HTTP code.
  Future<http.Response> _send(Future<http.Response> Function() call) async {
    if (_checksCertificates) await _certTrustStore.ensureLoaded();
    _lastCertRejection = null;
    final http.Response response;
    try {
      response = await call();
    } on TimeoutException catch (e) {
      throw ApiTimeoutException(e.toString());
    } on HandshakeException catch (e) {
      // badCertificateCallback ran and returned false just before this was
      // thrown, so _lastCertRejection holds the specific reason (untrusted
      // vs. changed-since-pinned) and the fingerprint to show the user.
      throw _lastCertRejection ?? ApiNetworkException(e.toString());
    } on SocketException catch (e) {
      throw ApiNetworkException(e.toString());
    } on http.ClientException catch (e) {
      throw ApiNetworkException(e.toString());
    }

    final status = response.statusCode;
    if (status == 200 || status == 201 || status == 202 || status == 204) {
      return response;
    }
    if (status == 401) {
      throw ApiUnauthorizedException(_errorMessage(response));
    }
    if (status == 429) {
      throw ApiRateLimitedException(_errorMessage(response));
    }
    if (status >= 500) {
      throw ApiServerException(_errorMessage(response), statusCode: status);
    }
    // dart:io's HttpClient never auto-follows a redirect on a non-GET
    // request (the plain http.Client backing this class is a thin wrapper
    // over it), so a plain-http URL in front of a proxy that redirects to
    // https (like deploy/standalone-tls/nginx.conf) lands here with the
    // redirect's HTML body rather than JSON. Surface that plainly instead of
    // failing obscurely in the JSON decode a caller does next.
    if (status >= 300 && status < 400) {
      throw ApiRejectedException(
        'The server redirected this request (HTTP $status). If the server URL '
        'starts with http://, try https:// instead.',
        statusCode: status,
      );
    }
    throw ApiRejectedException(
      _errorMessage(response),
      statusCode: status,
      errorBody: _errorObject(response),
    );
  }

  /// The `error` object of a `{"error": {...}}` body, or null.
  Map<String, dynamic>? _errorObject(http.Response response) {
    try {
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      return body['error'] as Map<String, dynamic>?;
    } on Object {
      return null;
    }
  }

  /// The server's error shape is `{"error": {"code", "message"}}` (§5.2) —
  /// fall back to the raw body if it doesn't parse (e.g. an upstream proxy
  /// error page that never reached the app).
  String _errorMessage(http.Response response) {
    try {
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      final error = body['error'] as Map<String, dynamic>?;
      return (error?['message'] as String?) ?? response.body;
    } on Object {
      return response.body;
    }
  }
}
