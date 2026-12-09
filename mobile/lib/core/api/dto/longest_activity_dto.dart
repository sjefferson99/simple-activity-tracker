import '../tolerant_json.dart';

/// Mirrors the server's LongestActivityResponse (`GET
/// /api/v1/me/longest-activity`, API level 10, issue #227): the caller's
/// longest activity of one type in the past [days] days. Read tolerantly:
/// a missing or mistyped field is null, never a throw (docs/VERSIONING.md
/// §3.3).
class LongestActivityDto {
  /// The server's analysed distance; null when there's no activity of that
  /// type in the window.
  final double? distanceMeters;
  final String? activityId;
  final DateTime? startedAt;
  final int? days;

  const LongestActivityDto({this.distanceMeters, this.activityId, this.startedAt, this.days});

  factory LongestActivityDto.fromJson(Map<String, dynamic> json) {
    final startedAt = readString(json, 'started_at');
    final distance = readDouble(json, 'distance_meters');
    return LongestActivityDto(
      distanceMeters: distance != null && distance > 0 ? distance : null,
      activityId: readString(json, 'activity_id'),
      startedAt: startedAt == null ? null : DateTime.tryParse(startedAt),
      days: readInt(json, 'days'),
    );
  }
}
