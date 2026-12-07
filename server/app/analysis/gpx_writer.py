import xml.etree.ElementTree as ET

import gpxpy.gpx

from app.analysis.track import Track

# Garmin's TrackPointExtension v1: the same namespace and prefix the phone
# writes heart rate in (issue #243, mobile's RunGpxLog), and what Strava and
# Garmin Connect read.
GARMIN_TPX_NS = "http://www.garmin.com/xmlschemas/TrackPointExtension/v1"
_GARMIN_TPX_PREFIX = "gpxtpx"


def _hr_extension(hr_bpm: float) -> ET.Element:
    extension = ET.Element(f"{{{GARMIN_TPX_NS}}}TrackPointExtension")
    hr = ET.SubElement(extension, f"{{{GARMIN_TPX_NS}}}hr")
    hr.text = str(round(hr_bpm))
    return extension


def track_to_gpx_bytes(track: Track, creator: str = "simple-activity-tracker") -> bytes:
    """Serializes a Track back to GPX bytes — the inverse of parse_gpx(). Used
    to convert non-GPX import sources (TCX, FIT) to GPX at import time, so
    the blob store's .gpx convention and every existing GPX-consuming code
    path (AnalyzerV1, download, export) need no format-awareness. Round-trips
    through gpxpy (the same library gpx_parser.py reads with) rather than
    hand-rolling XML, so the output is guaranteed valid input to parse_gpx()
    again. Heart rate is kept as gpxtpx:hr (issue #244); the namespace is
    declared only when some point has one, like the phone's own files."""
    gpx = gpxpy.gpx.GPX()
    gpx.creator = creator
    has_hr = False
    for segment in track.segments:
        gpx_track = gpxpy.gpx.GPXTrack()
        gpx.tracks.append(gpx_track)
        gpx_segment = gpxpy.gpx.GPXTrackSegment()
        gpx_track.segments.append(gpx_segment)
        for point in segment.points:
            gpx_point = gpxpy.gpx.GPXTrackPoint(
                latitude=point.lat,
                longitude=point.lon,
                elevation=point.ele,
                time=point.time,
            )
            if point.hr_bpm is not None:
                gpx_point.extensions.append(_hr_extension(point.hr_bpm))
                has_hr = True
            gpx_segment.points.append(gpx_point)
    if has_hr:
        gpx.nsmap[_GARMIN_TPX_PREFIX] = GARMIN_TPX_NS
    return gpx.to_xml().encode("utf-8")
