import 'package:flutter/material.dart';

/// Heart rate zone colours (issue #245), the same values as the web pages'
/// (`server/app/analysis/hr_zones.py`): grey, blue, green, amber and red for
/// zones 1–5, and a paler grey below zone 1.
const List<Color> kHeartRateZoneColors = [
  Color(0xFF94A3B8),
  Color(0xFF3B82F6),
  Color(0xFF22C55E),
  Color(0xFFF59E0B),
  Color(0xFFEF4444),
];

const Color kBelowHeartRateZonesColor = Color(0xFFCBD5E1);

/// The colour for zone 0 (below zone 1) to 5.
Color heartRateZoneColor(int zone) =>
    zone <= 0 ? kBelowHeartRateZonesColor : kHeartRateZoneColors[zone.clamp(1, 5) - 1];
