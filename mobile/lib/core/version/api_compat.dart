/// App <-> server compatibility levels — see docs/VERSIONING.md §2.
///
/// Pure Dart: decisions about what the app may send or call are made from
/// these integers and the server's reported level, never from release
/// version strings.
library;

/// The server API level this app was built against. Always equal to the
/// server's `API_LEVEL` in the same commit (`server/app/api_compat.py`) —
/// test/core/version/api_compat_test.dart fails if they drift.
const kAppApiLevel = 16;

/// The oldest server API level this app still supports. Raise it only when
/// deliberately dropping support for older servers — every server release so
/// far (level 0 included) must keep working until then.
const kMinServerApiLevel = 0;

/// The level assumed for a server that predates `GET /api/v1/server-info`
/// (every release up to v1.2.4). Also the safe fallback whenever the level
/// can't be determined: level 0 is what every server accepts.
const kLegacyServerApiLevel = 0;

/// First API level at which each capability exists. The app gates on these
/// (`serverApiLevel >= ...`) rather than on literal numbers scattered around.
abstract final class ApiLevels {
  /// Upload summary accepts `max_speed_mps`, `elevation_gain_meters` and
  /// split `target_speed_mps`; `/server-info` exists; unknown request
  /// fields are ignored rather than rejected.
  static const uploadExtendedStats = 1;

  /// Live tracking and sharing (issue #130): `/live/...`, `/users`,
  /// `/me/shares`, `/me/live-sharing`.
  static const liveTracking = 2;

  /// Saved split configs store an optional repeat-block `layout` beside the
  /// flat `custom_splits` (issue #233).
  static const splitConfigLayout = 3;

  /// Split library (issue #143): folders on configs, read-only templates
  /// from split repos, `/split-sources` and import/export.
  static const splitLibrary = 4;

  /// Strava import can refresh existing activities (`update_existing`), and
  /// import results gain an `updated` status and count (issue #244). The
  /// app doesn't use the import endpoints.
  static const stravaReimport = 5;

  /// `GET/PATCH /me/settings` (issue #245): the user's max heart rate,
  /// synced between phone and web, and the highest recorded in the past
  /// year, which is the default when none is set.
  static const userSettings = 6;

  /// Split target modes (issue #226): split plans (saved configs, live
  /// sessions) take `rolling_target_mode`/`custom_target_modes`, uploaded
  /// splits a `target_mode`, and an activity's `split_plan` returns them.
  /// The GPX carries them regardless, as `sat:split_target_modes`.
  static const splitTargetModes = 7;

  /// Targets judged on grade adjusted pace (issue #254): split plans take
  /// `targets_on_gap`, an activity's `split_plan` returns it, and
  /// `/me/settings` has `split_targets_on_gap_default`. The GPX carries it
  /// regardless, as `sat:split_targets_on_gap`.
  static const splitTargetsOnGap = 8;

  /// Editable heart rate zones (issue #248): `/me/settings` has
  /// `resting_hr_bpm` and `hr_zones` (basis and five floors; null = the
  /// default 50/60/70/80/90 % of max HR).
  static const heartRateZoneSettings = 9;

  /// `GET /me/longest-activity` (issue #227): the longest run in the last
  /// 30 days, for the "more than 10% longer" warning on a planned run.
  static const longestActivity = 10;

  /// Named paces (issue #277): run plans (saved configs) take `paces`,
  /// `rolling_target_pace`, `custom_target_paces` and layout `pace`/`paces`,
  /// and `/me/settings` has `core_paces`. Responses still carry the resolved
  /// numbers, so an app that ignores the names keeps working.
  static const namedPaces = 11;

  /// Editable templates (issue #298): a template's name and plan are
  /// changed in place through `/split-configs/{id}/customisation` (PATCH to
  /// save, DELETE to reset to the original), and `/split-configs/{id}/copy`
  /// copies it. Split configs gain `customisable`, `modified`,
  /// `original_updated`, `original_name` and `template_note`. The app keys
  /// off `customisable`, which only such a server sends.
  static const editableTemplates = 12;

  /// Heart rate split targets judged on the server (issue #301): uploaded
  /// splits take `hr_target_min_bpm`/`hr_target_max_bpm`, and analysed
  /// splits with a target gain `hr_target`, `hr_verdict`,
  /// `hr_seconds_judged` and `hr_seconds_in_range`. The GPX carries the
  /// targets regardless, as `sat:split_hr_targets`.
  static const hrSplitTargets = 13;

  /// Heart rate targets in run plans (issue #308): saved configs take
  /// `rolling_hr_target`, `custom_hr_targets` and layout
  /// `hr_target`/`hr_targets`, each a bpm range or a zone and bound. Below
  /// this level the app refuses to save a plan with heart rate targets
  /// (docs/HR-SPLIT-TARGETS-PLAN.md D11), since they'd be lost.
  static const hrRunPlans = 14;

  /// Training plans (issue #311): `/training-plans` (list with steps, their
  /// run plans and the active attempt; create, patch, delete; attempts) and
  /// `/training-plan-attempts` (abandon, completions PUT/DELETE by a client
  /// uid, tolerance check). The app hides training plans below this level.
  static const trainingPlans = 15;

  /// Training plans in the split library (issue #313): template plans from
  /// a repo in `GET /training-plans` (`read_only`, `source`, `folder`,
  /// `folder_name`; PATCH/DELETE of one is 403 `read_only`), `POST
  /// /training-plans/{id}/copy`, and export/import (web only in the app).
  static const trainingPlanLibrary = 16;
}

enum ServerCompatibility {
  /// Within each other's supported range.
  compatible,

  /// The server no longer supports an app this old — update the app.
  appTooOld,

  /// This app no longer supports a server this old — update the server.
  serverTooOld,
}

ServerCompatibility assessCompatibility({
  required int serverApiLevel,
  required int serverMinAppApiLevel,
  int appApiLevel = kAppApiLevel,
  int minServerApiLevel = kMinServerApiLevel,
}) {
  if (appApiLevel < serverMinAppApiLevel) return ServerCompatibility.appTooOld;
  if (serverApiLevel < minServerApiLevel) return ServerCompatibility.serverTooOld;
  return ServerCompatibility.compatible;
}
