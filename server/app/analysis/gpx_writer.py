import xml.etree.ElementTree as ET

import gpxpy.gpx

from app.analysis.track import Track

# Garmin's TrackPointExtension v1: the same namespace and prefix the phone
# writes heart rate in (issue #243, mobile's RunGpxLog), and what Strava and
# Garmin Connect read.
GARMIN_TPX_NS = "http://www.garmin.com/xmlschemas/TrackPointExtension/v1"
_GARMIN_TPX_PREFIX = "gpxtpx"


def _track_point_extension(hr_bpm: float | None, cadence: float | None) -> ET.Element:
    """gpxtpx:hr then gpxtpx:cad, the order the TrackPointExtension v1
    schema requires; each only when known. Both are whole numbers."""
    extension = ET.Element(f"{{{GARMIN_TPX_NS}}}TrackPointExtension")
    if hr_bpm is not None:
        ET.SubElement(extension, f"{{{GARMIN_TPX_NS}}}hr").text = str(round(hr_bpm))
    if cadence is not None:
        ET.SubElement(extension, f"{{{GARMIN_TPX_NS}}}cad").text = str(round(cadence))
    return extension


def track_to_gpx_bytes(track: Track, creator: str = "simple-activity-tracker") -> bytes:
    """Serializes a Track back to GPX bytes — the inverse of parse_gpx(). Used
    to convert non-GPX import sources (TCX, FIT) to GPX at import time, so
    the blob store's .gpx convention and every existing GPX-consuming code
    path (AnalyzerV1, download, export) need no format-awareness. Round-trips
    through gpxpy (the same library gpx_parser.py reads with) rather than
    hand-rolling XML, so the output is guaranteed valid input to parse_gpx()
    again. Heart rate and cadence are kept as gpxtpx:hr and gpxtpx:cad
    (issues #244, #253); the namespace is declared only when some point has
    one, like the phone's own files."""
    gpx = gpxpy.gpx.GPX()
    gpx.creator = creator
    has_garmin = False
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
            if point.hr_bpm is not None or point.cadence is not None:
                gpx_point.extensions.append(_track_point_extension(point.hr_bpm, point.cadence))
                has_garmin = True
            gpx_segment.points.append(gpx_point)
    if has_garmin:
        gpx.nsmap[_GARMIN_TPX_PREFIX] = GARMIN_TPX_NS
    return gpx.to_xml().encode("utf-8")
