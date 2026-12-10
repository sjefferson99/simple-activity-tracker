import '../../../domain/tracking/heart_rate_zones.dart';
import '../../../domain/tracking/run_paces.dart';
import '../tolerant_json.dart';

/// Mirrors the server's UserSettingsResponse (`GET/PATCH /api/v1/me/settings`,
/// API level 6, issue #245; resting HR and zones from level 9, issue #248).
/// Read tolerantly: a missing or mistyped field is null, never a throw
/// (docs/VERSIONING.md §3.3).
class UserSettingsDto {
  /// The max heart rate the user set; null means "use the highest recorded".
  final int? maxHrBpm;

  /// Highest heart rate held for ~10 s in any activity in the past year.
  final int? observedMaxHrBpm;

  /// The resting heart rate the user set (level 9); null when not set, or
  /// from an older server.
  final int? restingHrBpm;

  /// The user's own zones (level 9); null means the default, and also covers
  /// an older server, a basis this app doesn't know, or zones that don't
  /// validate here.
  final HeartRateZoneScheme? hrZones;

  /// The user's core paces (level 10, issue #277); none set from an older
  /// server, which the caller tells apart by API level.
  final CorePaces corePaces;

  const UserSettingsDto({
    this.maxHrBpm,
    this.observedMaxHrBpm,
    this.restingHrBpm,
    this.hrZones,
    this.corePaces = CorePaces.none,
  });

  factory UserSettingsDto.fromJson(Map<String, dynamic> json) => UserSettingsDto(
    maxHrBpm: readInt(json, 'max_hr_bpm'),
    observedMaxHrBpm: readInt(json, 'observed_max_hr_bpm'),
    restingHrBpm: readInt(json, 'resting_hr_bpm'),
    hrZones: readHeartRateZoneScheme(readMap(json, 'hr_zones')),
    corePaces: CorePaces.fromJson(json['core_paces']),
  );
}

/// A `{basis, floors}` object as a scheme, or null when it's missing, has a
/// basis this app doesn't know, or doesn't validate.
HeartRateZoneScheme? readHeartRateZoneScheme(Map<String, dynamic>? json) {
  final basis = HeartRateZoneBasis.fromWire(readString(json, 'basis'));
  final raw = json?['floors'];
  if (basis == null || raw is! List) return null;
  final floors = raw.whereType<int>().toList();
  if (floors.length != raw.length) return null;
  if (heartRateZoneSchemeError(basis, floors) != null) return null;
  return HeartRateZoneScheme(basis: basis, floors: List.unmodifiable(floors));
}

/// A `PATCH /me/settings` body: only the fields marked as present are sent,
/// so a setting this app (or this change) doesn't touch is left alone. The
/// caller gates resting HR and zones on `ApiLevels.heartRateZoneSettings`,
/// and core paces on `ApiLevels.namedPaces`.
class UserSettingsPatchDto {
  final bool hasMaxHr;
  final int? maxHrBpm;
  final bool hasRestingHr;
  final int? restingHrBpm;
  final bool hasZones;

  /// The default scheme (or null) is sent as null: "reset to the default".
  final HeartRateZoneScheme? hrZones;

  /// All four core paces replace the server's when sent.
  final bool hasCorePaces;
  final CorePaces corePaces;

  const UserSettingsPatchDto({
    this.hasMaxHr = false,
    this.maxHrBpm,
    this.hasRestingHr = false,
    this.restingHrBpm,
    this.hasZones = false,
    this.hrZones,
    this.hasCorePaces = false,
    this.corePaces = CorePaces.none,
  });

  bool get isEmpty => !hasMaxHr && !hasRestingHr && !hasZones && !hasCorePaces;

  Map<String, dynamic> toJson() {
    final zones = hrZones;
    return {
      if (hasMaxHr) 'max_hr_bpm': maxHrBpm,
      if (hasRestingHr) 'resting_hr_bpm': restingHrBpm,
      if (hasZones)
        'hr_zones': zones == null || zones.isDefault
            ? null
            : {'basis': zones.basis.wire, 'floors': zones.floors},
      if (hasCorePaces) 'core_paces': corePaces.toJson(),
    };
  }
}
