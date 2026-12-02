import '../tolerant_json.dart';

/// Mirrors the server's UserSettingsResponse (`GET/PATCH /api/v1/me/settings`,
/// API level 6, issue #245). Read tolerantly: a missing or mistyped field is
/// null, never a throw (docs/VERSIONING.md §3.3).
class UserSettingsDto {
  /// The max heart rate the user set; null means "use the highest recorded".
  final int? maxHrBpm;

  /// Highest heart rate held for ~10 s in any activity in the past year.
  final int? observedMaxHrBpm;

  const UserSettingsDto({this.maxHrBpm, this.observedMaxHrBpm});

  factory UserSettingsDto.fromJson(Map<String, dynamic> json) => UserSettingsDto(
    maxHrBpm: readInt(json, 'max_hr_bpm'),
    observedMaxHrBpm: readInt(json, 'observed_max_hr_bpm'),
  );
}
