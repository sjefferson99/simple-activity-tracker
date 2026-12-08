from dataclasses import dataclass
from datetime import datetime


@dataclass(frozen=True)
class Point:
    lat: float
    lon: float
    ele: float | None
    time: datetime
    # From the optional sat:accuracy/sat:has_accuracy GPX extensions (mobile
    # only, see gpx_parser.parse_gpx) — None when absent/unmeasured, distinct
    # from a genuinely good accuracy value.
    accuracy_m: float | None = None
    # From the optional sat:speed/sat:has_speed GPX extensions (mobile only,
    # see gpx_parser.parse_gpx) — the GNSS chip's own Doppler-derived speed
    # for this fix, None when absent/unmeasured. Same "missing is not the
    # same as a measured zero" treatment as accuracy_m: a platform can report
    # a bare 0.0 for "no speed available" rather than omitting the field, so
    # has_speed is what actually distinguishes the two (see mobile's
    # LocationSample.hasSpeed doc for why).
    speed_mps: float | None = None
    # From the optional sat:pressure_hpa GPX extension (mobile only, issue
    # #184): the phone's barometer reading around this fix. None when absent
    # (no barometer, older app, imports). Parsed but not used by the analysis
    # yet.
    pressure_hpa: float | None = None
    # Heart rate at this fix (issue #244): a GPX's Garmin TrackPointExtension
    # gpxtpx:hr (what the phone writes since #243, and what Strava and Garmin
    # exports use), a TCX HeartRateBpm or a FIT record's heart_rate. None
    # when the file has none for this point.
    hr_bpm: float | None = None
    # Cadence at this fix (issue #253), in Garmin's unit: revolutions per
    # minute for cycling, one foot's steps per minute (half the step rate)
    # for running and walking. From a GPX's gpxtpx:cad (the phone writes it
    # from its accelerometer), a TCX <Cadence>/<RunCadence> or a FIT record's
    # cadence. None when the file has none for this point. 0 is a real
    # reading (coasting, standing).
    cadence: float | None = None
    # From the optional sat:wheel_distance / sat:wheel_speed GPX extensions
    # (mobile only, issue #281): a ride's Bluetooth wheel speed sensor. The
    # metres the phone has credited from the wheel so far this activity
    # (cumulative, so the difference between two fixes is what it credited
    # between them), and the wheel's speed. None when the phone had no wheel
    # sensor in use at this fix.
    wheel_distance_m: float | None = None
    wheel_speed_mps: float | None = None


@dataclass(frozen=True)
class Segment:
    points: list[Point]


@dataclass(frozen=True)
class Track:
    """A parsed GPX track — pure Dart-equivalent dataclasses, no gpxpy types
    leak past app/analysis/gpx_parser.py (same discipline as LocationSample
    vs geolocator in the mobile app)."""

    segments: list[Segment]
    # The GPX root's creator attribute — tells our own app's raw phone-GPS
    # altitude apart from imports (see elevation.is_phone_gps_track). None
    # for FIT/TCX parses and hand-built tracks.
    creator: str | None = None
    # When the phone's run clock ran (sat:clock_spans, issue #161): each
    # (start, end) is Start or a resume to a pause or Stop, end None for a
    # span still open when the file was written. None when the file doesn't
    # say (older app versions, imports); the analyzer then falls back to the
    # fixes' own timestamps per segment.
    clock_spans: tuple[tuple[datetime, datetime | None], ...] | None = None

    @property
    def point_count(self) -> int:
        return sum(len(segment.points) for segment in self.segments)


# A point whose sat:accuracy extension reports worse than this is dropped by
# drop_inaccurate_points() — same 25m threshold and "missing accuracy is not
# the same as good accuracy" treatment as mobile MetricsEngine's own live
# filter (_maxAcceptableAccuracyMeters). A GPX with no accuracy data at all
# (an old recording, a non-mobile import) is unaffected: Point.accuracy_m is
# None, which never triggers this filter.
MAX_ACCEPTABLE_ACCURACY_M = 25.0

# Readings outside this range are a sensor glitch (a strap losing skin
# contact can report 0 or a spike), not a heart rate, and are dropped at
# parse time by plausible_hr().
_MIN_PLAUSIBLE_HR_BPM = 20.0
_MAX_PLAUSIBLE_HR_BPM = 250.0


def plausible_hr(value: float | None) -> float | None:
    """`value` if it's a believable heart rate, else None. Shared by every
    parser so GPX, TCX and FIT apply the same rule."""
    if value is None or value != value:  # None or NaN
        return None
    return value if _MIN_PLAUSIBLE_HR_BPM <= value <= _MAX_PLAUSIBLE_HR_BPM else None


# Garmin stores cadence in one byte; 255 is FIT's "invalid". Nobody pedals or
# strides at more than this, so anything higher is a glitch.
_MAX_PLAUSIBLE_CADENCE = 250.0


def plausible_cadence(value: float | None) -> float | None:
    """`value` if it's a believable cadence (0 included: coasting), else
    None. Shared by every parser, like plausible_hr."""
    if value is None or value != value:  # None or NaN
        return None
    return value if 0.0 <= value <= _MAX_PLAUSIBLE_CADENCE else None


def drop_inaccurate_points(points: list[Point]) -> list[Point]:
    """Excludes points whose sat:accuracy extension reports worse than
    MAX_ACCEPTABLE_ACCURACY_M — chiefly the stale/cold fix mobile devices
    sometimes report before GPS has a real lock (issue #83: such a point
    could become an analysis' `start`, skew its `bounds`, and appear as a
    stray marker on the map, even though the implied-speed jump check already
    excludes the *step* into/out of it). Shared by AnalyzerV1 and
    track_sampling.sample_track so the map and the analysis agree on which
    points are trustworthy. A point with no accuracy data at all
    (accuracy_m is None) is always kept."""
    return [p for p in points if p.accuracy_m is None or p.accuracy_m <= MAX_ACCEPTABLE_ACCURACY_M]
