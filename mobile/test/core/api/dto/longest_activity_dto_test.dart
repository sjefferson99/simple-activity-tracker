import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/dto/longest_activity_dto.dart';

void main() {
  test('reads the server response', () {
    final dto = LongestActivityDto.fromJson({
      'activity_type': 'running',
      'days': 30,
      'since': '2026-11-09T10:00:00Z',
      'distance_meters': 12345.6,
      'activity_id': 'abc',
      'started_at': '2026-12-06T08:30:00Z',
    });
    expect(dto.distanceMeters, 12345.6);
    expect(dto.activityId, 'abc');
    expect(dto.startedAt, DateTime.utc(2026, 12, 6, 8, 30));
    expect(dto.days, 30);
  });

  test('no run in the window reads as nulls', () {
    final dto = LongestActivityDto.fromJson({
      'activity_type': 'running',
      'days': 30,
      'distance_meters': null,
      'activity_id': null,
      'started_at': null,
    });
    expect(dto.distanceMeters, isNull);
    expect(dto.startedAt, isNull);
  });

  test('missing or mistyped fields never throw', () {
    final dto = LongestActivityDto.fromJson({
      'distance_meters': '12 km',
      'started_at': 'yesterday',
      'days': 'thirty',
    });
    expect(dto.distanceMeters, isNull);
    expect(dto.startedAt, isNull);
    expect(dto.days, isNull);
    expect(LongestActivityDto.fromJson({}).distanceMeters, isNull);
  });

  test('a zero distance reads as no run', () {
    expect(LongestActivityDto.fromJson({'distance_meters': 0}).distanceMeters, isNull);
  });
}
