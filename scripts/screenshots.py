# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright==1.65.1", "requests==2.34.2"]
# ///
"""Takes the README's web screenshots from a throwaway stack running demo data.

Start the throwaway stack first, so the images can't show real data:

    docker compose -f deploy/compose.screenshots.yml up -d --build --wait

Then retake only the images a change visibly altered, because every image
stays in git history for good:

    uv run scripts/screenshots.py activities activity
    uv run scripts/screenshots.py --list

The first run seeds the empty database with generic demo people, plans and
synthetic activities (computed loops in public parks, never a recorded
track). It refuses to run against any server whose admin isn't the throwaway
stack's demo admin. See docs/SCREENSHOTS.md.
"""

import argparse
import datetime as dt
import itertools
import json
import math
import os
import random
import sys
import uuid
from dataclasses import dataclass, field
from pathlib import Path

import requests
from playwright.sync_api import Page, expect, sync_playwright

BASE_URL = os.getenv("SAT_SCREENSHOT_URL", "http://127.0.0.1:8099")
OUTPUT_DIR = Path(__file__).resolve().parent.parent / "docs" / "images" / "web"
VIEWPORT = {"width": 1280, "height": 860}

# The throwaway stack's bootstrap admin: see deploy/compose.screenshots.yml.
DEMO_ADMIN = ("demo-admin@screenshots.invalid", "screenshots-demo-password")
# Every demo address ends in .invalid, which can never be a real mailbox.
ATHLETE = ("alex.morgan@screenshots.invalid", "Alex Morgan")
FRIEND = ("sam.lee@screenshots.invalid", "Sam Lee")
PASSWORD = "screenshots-demo-password"  # noqa: S105 - the throwaway stack's demo accounts

# Demo activity ids are derived from this, so an account holding anything
# else isn't one this script seeded.
ID_NAMESPACE = uuid.UUID("5a7c0de5-2720-4c3e-9f00-5c4ee45b0272")

SHOTS = {}


def shot(function):
    """Registers a screenshot under the name of its function, which is its image name."""
    SHOTS[function.__name__] = function
    return function


# --- Synthetic tracks ---------------------------------------------------------


@dataclass(frozen=True)
class Loop:
    """A closed, gently wobbly loop around a public park's centre."""

    lat: float
    lon: float
    east_m: float
    north_m: float
    hill_m: float

    def polyline(self, n=720):
        """(lat, lon, metres along) for n+1 points round the loop, closing on the first."""
        m_per_deg_lat = 111_320.0
        m_per_deg_lon = m_per_deg_lat * math.cos(math.radians(self.lat))
        points = []
        for i in range(n + 1):
            theta = 2 * math.pi * i / n
            wobble = 1 + 0.07 * math.sin(3 * theta) + 0.04 * math.cos(5 * theta + 1)
            x = self.east_m * wobble * math.cos(theta)
            y = self.north_m * wobble * math.sin(theta)
            points.append((self.lat + y / m_per_deg_lat, self.lon + x / m_per_deg_lon, x, y))
        out, along = [], 0.0
        for i, (lat, lon, x, y) in enumerate(points):
            if i:
                along += math.hypot(x - points[i - 1][2], y - points[i - 1][3])
            out.append((lat, lon, along))
        return out


RUN_LOOP = Loop(51.5091, -0.1652, 560, 190, 4)
WALK_LOOP = Loop(51.5298, -0.1508, 360, 250, 6)
RIDE_LOOP = Loop(51.4432, -0.2745, 1900, 1450, 32)


@dataclass
class Demo:
    """One demo activity: who did what, how fast, against which plan."""

    key: str
    days_ago: int
    start_hour: float
    activity_type: str
    loop: Loop
    # (metres, m/s) stretches; the last one is held to `distance_m`.
    pace: list
    distance_m: float
    title: str
    notes: str = ""
    tags: list = field(default_factory=list)
    plan: dict | None = None
    # Split boundaries in metres and each split's target (m/s or None).
    splits: list = field(default_factory=list)
    heart_rate: bool = True
    # Added to the modelled heart rate: easy runs sit lower, in zone 2.
    hr_offset: float = 0
    # bpm the heart rate drifts up per km, as it does on a warm day.
    hr_drift: float = 0


def mps(pace_min_per_km):
    """m/s for a pace given as minutes per km, e.g. 5.5 for 5:30/km."""
    return 1000 / (pace_min_per_km * 60)


STEADY_PLAN = {
    "split_type": "distance_km",
    "split_value": 1,
    "rolling_target_mps": round(mps(5.5), 3),
    "targets_as": "pace",
}
# Alex's heart rate zones: the default % of max HR, 50/60/70/80/90.
MAX_HR = 188
ZONE_FLOORS = [math.ceil(MAX_HR * pct / 100) for pct in (50, 60, 70, 80, 90)]

# Alex's core paces (Settings), which plans can name instead of a number.
CORE_PACES = {"walk": 1.45, "slow_run": mps(6.0), "fast_run": mps(4.75), "sprint": mps(4.2)}
JOG = ("Intervals jog", mps(6.5))
REPS_HR = {"zone": 3, "bound": "at_most"}

INTERVALS = [(1000, CORE_PACES["slow_run"])]
INTERVALS += [(800, CORE_PACES["fast_run"]), (400, JOG[1])] * 3
INTERVALS += [(1000, CORE_PACES["slow_run"])]
INTERVAL_PLAN = {
    "split_type": "distance_km",
    "split_value": 1,
    "custom_splits": [[d, round(v, 3)] for d, v in INTERVALS],
    "paces": [{"name": JOG[0], "target_mps": round(JOG[1], 3)}],
    "custom_target_paces": ["slow_run", *["fast_run", JOG[0]] * 3, "slow_run"],
    # The jogs are capped at zone 3, so the reps don't start too soon.
    "custom_hr_targets": [None, *[None, REPS_HR] * 3, None],
    "layout": [
        {"split": [1000, round(INTERVALS[0][1], 3)], "pace": "slow_run"},
        {
            "repeat": 3,
            "splits": [[800, round(INTERVALS[1][1], 3)], [400, round(JOG[1], 3)]],
            "paces": ["fast_run", JOG[0]],
            "hr_targets": [None, REPS_HR],
        },
        {"split": [1000, round(INTERVALS[0][1], 3)], "pace": "slow_run"},
    ],
    "targets_as": "pace",
}
EASY_PLAN = {
    "split_type": "distance_km",
    "split_value": 1,
    "rolling_hr_target": {"zone": 2, "bound": "in"},
    "targets_as": "pace",
}
LONG_RUN_PLAN = {
    "split_type": "distance_km",
    "split_value": 1,
    "rolling_target_mps": round(mps(6.0), 3),
    "rolling_target_mode": "no_faster",
    "targets_as": "pace",
}


def km_splits(distance_m, target=None):
    count = math.ceil(distance_m / 1000)
    return [(min(1000.0, distance_m - 1000 * i), target) for i in range(count)]


def interval_splits():
    return [(float(d), v) for d, v in INTERVALS]


def offsets(stretches):
    """[(metres, m/s)] in a row as [(metres from the start, m/s)]."""
    out, start = [], 0.0
    for length, speed in stretches:
        out.append((start, speed))
        start += length
    return out


def intervals(key, days_ago, factors, notes=""):
    """The interval plan, each rep run at its target times a factor."""
    return Demo(
        key,
        days_ago,
        18.25,
        "running",
        RUN_LOOP,
        offsets([(d, v * f) for (d, v), f in zip(INTERVALS, factors, strict=False)]),
        sum(d for d, _ in INTERVALS),
        "Intervals",
        notes,
        ["intervals"],
        INTERVAL_PLAN,
        interval_splits(),
    )


def steady_5k(key, days_ago, factors, notes=""):
    steady = STEADY_PLAN["rolling_target_mps"]
    return Demo(
        key,
        days_ago,
        7.25,
        "running",
        RUN_LOOP,
        offsets([(1000, steady * f) for f in factors]),
        5000,
        "Steady 5K",
        notes,
        ["5k"],
        STEADY_PLAN,
        km_splits(5000, steady),
    )


def long_run(key, days_ago, km, pace):
    return Demo(
        key,
        days_ago,
        8.0,
        "running",
        RUN_LOOP,
        [(0, mps(pace))],
        km * 1000,
        "Long run",
        tags=["long"],
        plan=LONG_RUN_PLAN,
        splits=km_splits(km * 1000, LONG_RUN_PLAN["rolling_target_mps"]),
    )


def ride(key, days_ago, laps, speed, title):
    return Demo(
        key,
        days_ago,
        9.0,
        "cycling",
        RIDE_LOOP,
        [(0, speed)],
        laps * 10_600,
        title,
        tags=["bike"],
        splits=km_splits(laps * 10_600),
    )


def walk(key, days_ago, km, title, hour=12.5):
    return Demo(
        key,
        days_ago,
        hour,
        "walking",
        WALK_LOOP,
        [(0, 1.42)],
        km * 1000,
        title,
        splits=km_splits(km * 1000),
        heart_rate=False,
    )


def demos():
    """The last fortnight by hand, for the close-up images; three months of
    steadily improving training before it, for the Progress page."""
    recent = [
        long_run("long-0", 1, 12, 6.1),
        intervals(
            "intervals-0",
            2,
            [1.0, 1.005, 0.995, 1.0, 1.03, 0.995, 1.0, 1.0],
            "3 x 800 m with 400 m jog recoveries. Ran the second jog too fast.",
        ),
        Demo(
            "easy-0",
            4,
            7.5,
            "running",
            RUN_LOOP,
            [(0, mps(6.1))],
            6000,
            "Easy morning loop",
            "Kept it conversational. Heart rate crept up on the hill.",
            tags=["easy"],
            plan=EASY_PLAN,
            splits=km_splits(6000),
            hr_offset=-12,
            hr_drift=1.7,
        ),
        ride("ride-0", 6, 2, 7.2, "Sunday ride"),
        walk("walk-0", 7, 4, "Evening walk", hour=17.5),
        steady_5k(
            "steady-0",
            9,
            [1.0, 1.0, 0.96, 1.0, 1.04],
            "Drifted slow in the middle, pushed on at the end.",
        ),
        Demo(
            "recovery-0",
            12,
            7.5,
            "running",
            RUN_LOOP,
            [(0, mps(6.3))],
            4000,
            "Recovery jog",
            tags=["easy"],
            splits=km_splits(4000),
        ),
    ]
    rng = random.Random(272)  # noqa: S311 - repeatable demo data, not security
    history = []
    for week in range(2, 14):
        base, fitness = 7 * week, 1 - 0.004 * week
        reps = [fitness + rng.choice([0, 0, 0.005, -0.01, -0.03]) for _ in INTERVALS]
        history.append(intervals(f"intervals-{week}", base + 2, [1.0, *reps[1:-1], 1.0]))
        if week % 3 == 0:
            history.append(steady_5k(f"steady-{week}", base + 4, [fitness] * 5))
        else:
            history.append(
                Demo(
                    f"easy-{week}",
                    base + 4,
                    7.5,
                    "running",
                    RUN_LOOP,
                    [(0, mps(6.1) * fitness)],
                    6000,
                    "Easy morning loop",
                    tags=["easy"],
                    plan=EASY_PLAN,
                    splits=km_splits(6000),
                    hr_offset=-12,
                )
            )
        history.append(long_run(f"long-{week}", base + 1, max(7, 12 - week // 2), 6.15 / fitness))
        if week % 2 == 0:
            history.append(
                ride(f"ride-{week}", base + 6, 1 + week % 4 // 2, 6.9 * fitness, "Sunday ride")
            )
        else:
            history.append(walk(f"walk-{week}", base + 5, 4, "Lunchtime walk"))
    return recent + history


def client_id(key):
    return str(uuid.uuid5(ID_NAMESPACE, key))


def iso(t):
    return t.strftime("%Y-%m-%dT%H:%M:%S.") + f"{t.microsecond // 1000:03d}Z"


def track(demo, started_at):
    """One fix a second: (time, lat, lon, ele, speed, heart rate, cadence)."""
    rng = random.Random(demo.key)  # noqa: S311 - repeatable demo data, not security
    line = demo.loop.polyline()
    lap = line[-1][2]

    def where(along):
        along %= lap
        lo, hi = 0, len(line) - 1
        while hi - lo > 1:
            mid = (lo + hi) // 2
            lo, hi = (mid, hi) if line[mid][2] <= along else (lo, mid)
        (lat0, lon0, d0), (lat1, lon1, d1) = line[lo], line[hi]
        f = (along - d0) / (d1 - d0) if d1 > d0 else 0
        return lat0 + (lat1 - lat0) * f, lon0 + (lon1 - lon0) * f

    def elevation(along):
        phase = 2 * math.pi * along / lap
        return 24 + demo.loop.hill_m * (math.sin(phase) + 0.35 * math.sin(3 * phase + 0.6))

    def target_speed(along):
        speed = demo.pace[0][1]
        for start, v in demo.pace:
            if along >= start:
                speed = v
        return speed

    points, along, t, hr = [], 0.0, started_at, 95.0
    wander = rng.uniform(0, 6)
    while along < demo.distance_m:
        grade = (elevation(along + 5) - elevation(along - 5)) / 10
        speed = target_speed(along) * (1 + 0.008 * math.sin(along / 230 + wander) - 0.5 * grade)
        speed *= min(1.0, 0.4 + (t - started_at).total_seconds() / 6)  # pulling away
        lat, lon = where(along)
        effort = 80 + 21 * speed if demo.activity_type == "running" else 95 + 6 * speed
        effort += demo.hr_offset + demo.hr_drift * along / 1000
        hr += (effort + 40 * grade - hr) / 25
        cadence = round(84 + 6 * math.sin(along / 400)) if demo.activity_type == "cycling" else None
        points.append(
            (t, lat, lon, elevation(along), speed, round(hr + rng.uniform(-1, 1)), cadence)
        )
        along += speed
        t += dt.timedelta(seconds=1)
    return points


def hr_spec(target):
    """A plan's zone target as the GPX records it: Alex's bpm, and the zone."""
    if not target:
        return "", ""
    zone = target["zone"]
    low = ZONE_FLOORS[zone - 1]
    high = ZONE_FLOORS[zone] - 1 if zone < 5 else MAX_HR
    return {
        "in": (f"{low}-{high}", f"z{zone}"),
        "at_most": (f"-{high}", f"z{zone}-"),
        "at_least": (f"{low}-", f"z{zone}+"),
    }[target["bound"]]


def gpx_document(demo, points):
    plan = demo.plan
    head = []
    if plan:
        head += [
            f"<sat:split_type>{plan['split_type']}</sat:split_type>",
            f"<sat:split_value>{plan['split_value']}</sat:split_value>",
        ]
        if plan.get("custom_splits"):
            spec = ";".join(f"{d:g}@{v}" for d, v in plan["custom_splits"])
            head.append(f"<sat:split_plan>{spec}</sat:split_plan>")
        if plan.get("rolling_target_mps"):
            head.append(f"<sat:split_target>{plan['rolling_target_mps']}</sat:split_target>")
        if plan.get("rolling_target_mode", "exact") != "exact":
            head.append(
                f"<sat:split_target_modes>{plan['rolling_target_mode']}</sat:split_target_modes>"
            )
        head.append(f"<sat:split_targets_as>{plan['targets_as']}</sat:split_targets_as>")
        targets = (
            plan["custom_hr_targets"]
            if plan.get("custom_hr_targets")
            else [plan.get("rolling_hr_target")]
        )
        if any(targets):
            specs = [hr_spec(t) for t in targets]
            bpm = ";".join(b for b, _ in specs)
            zones = ";".join(z for _, z in specs)
            head.append(f"<sat:split_hr_targets>{bpm}</sat:split_hr_targets>")
            head.append(f"<sat:split_hr_target_zones>{zones}</sat:split_hr_target_zones>")
    head.append(f"<sat:clock_spans>{iso(points[0][0])}/{iso(points[-1][0])}</sat:clock_spans>")

    rows = []
    for t, lat, lon, ele, speed, hr, cadence in points:
        sensors = ""
        if demo.heart_rate or cadence is not None:
            sensors = (
                "<gpxtpx:TrackPointExtension>"
                + (f"<gpxtpx:hr>{hr}</gpxtpx:hr>" if demo.heart_rate else "")
                + (f"<gpxtpx:cad>{cadence}</gpxtpx:cad>" if cadence is not None else "")
                + "</gpxtpx:TrackPointExtension>"
            )
        rows.append(
            f'<trkpt lat="{lat:.7f}" lon="{lon:.7f}"><ele>{ele:.1f}</ele><time>{iso(t)}</time>'
            f"<extensions><sat:accuracy>4.0</sat:accuracy><sat:has_accuracy>true</sat:has_accuracy>"
            f"<sat:speed>{speed:.2f}</sat:speed><sat:has_speed>true</sat:has_speed>{sensors}</extensions></trkpt>"
        )
    return (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<gpx xmlns="http://www.topografix.com/GPX/1/1" '
        'xmlns:sat="https://simple-activity-tracker.local/gpx-extensions" '
        'xmlns:gpxtpx="http://www.garmin.com/xmlschemas/TrackPointExtension/v1" '
        'version="1.1" creator="Simple Activity Tracker">\n'
        f"<extensions>{''.join(head)}</extensions>\n<trk><trkseg>\n"
        + "\n".join(rows)
        + "\n</trkseg></trk></gpx>\n"
    )


def summary_json(demo, points):
    """What the phone would have uploaded alongside the GPX."""
    splits, index, split_start, boundary, cumulative = [], 0, 0, 0.0, 0.0
    ends = []
    for length, target in demo.splits:
        boundary += length
        ends.append((boundary, length, target))
    for i, point in enumerate(points):
        cumulative += point[4]
        if index < len(ends) and (cumulative >= ends[index][0] or i == len(points) - 1):
            _end, length, target = ends[index]
            seconds = i + 1 - split_start
            split = {
                "index": index + 1,
                "duration_seconds": float(seconds),
                "avg_speed_mps": round(length / seconds, 3),
                "distance_m": length,
            }
            if target:
                split["target_speed_mps"] = round(target, 3)
                split["target_mode"] = (demo.plan or {}).get("rolling_target_mode", "exact")
            splits.append(split)
            index, split_start = index + 1, i + 1
    seconds = float(len(points))
    climb = sum(max(0.0, b[3] - a[3]) for a, b in itertools.pairwise(points))
    return {
        "client_activity_id": client_id(demo.key),
        "activity_type": demo.activity_type,
        "started_at": iso(points[0][0]),
        "ended_at": iso(points[-1][0] + dt.timedelta(seconds=1)),
        "moving_seconds": seconds,
        "distance_meters": round(demo.distance_m, 1),
        "avg_speed_mps": round(demo.distance_m / seconds, 3),
        "max_speed_mps": round(max(p[4] for p in points), 3),
        "elevation_gain_meters": round(climb, 1),
        "splits": splits,
        "source": {"platform": "android", "app_version": "demo"},
    }


# --- Server --------------------------------------------------------------------


class Api:
    """Calls /api/v1 as one user, with a bearer token."""

    def __init__(self, email, password):
        self.session = requests.Session()
        response = self.session.post(
            f"{BASE_URL}/api/v1/auth/login",
            timeout=30,
            json={
                "email": email,
                "password": password,
                "device_name": "Pixel 8",
            },
        )
        self.ok = response.status_code == 200
        if self.ok:
            body = response.json()
            self.user = body["user"]
            self.session.headers["Authorization"] = f"Bearer {body['token']}"

    def call(self, method, path, **kwargs):
        response = self.session.request(method, f"{BASE_URL}/api/v1{path}", timeout=60, **kwargs)
        if not response.ok:
            sys.exit(f"{method} {path} failed: HTTP {response.status_code} {response.text[:300]}")
        return response.json() if response.content else None


def seed_athlete(alex):
    alex.call(
        "PATCH",
        "/me/settings",
        json={
            "core_paces": {name: round(v, 3) for name, v in CORE_PACES.items()},
            "max_hr_bpm": MAX_HR,
            "resting_hr_bpm": 52,
        },
    )
    for name, plan in [
        ("Steady 5K", STEADY_PLAN),
        ("Intervals 3 x 800 m", INTERVAL_PLAN),
        ("Long run", LONG_RUN_PLAN),
        ("Easy Z2", EASY_PLAN),
    ]:
        alex.call("POST", "/split-configs", json={"name": name, "folder": "Running", "plan": plan})
    # The default library: this repo's splits/ folder, fetched from GitHub.
    for source in alex.call("GET", "/split-sources")["sources"]:
        alex.call("POST", f"/split-sources/{source['id']}/sync")

    today = dt.datetime.now(dt.UTC).replace(hour=0, minute=0, second=0, microsecond=0)
    ids = {}
    for demo in demos():
        started_at = today - dt.timedelta(days=demo.days_ago, hours=-demo.start_hour)
        points = track(demo, started_at)
        files = {
            "summary": (None, json.dumps(summary_json(demo, points)), "application/json"),
            "gpx": ("activity.gpx", gpx_document(demo, points).encode(), "application/gpx+xml"),
        }
        activity = alex.call("POST", "/activities", files=files)
        alex.call(
            "PATCH",
            f"/activities/{activity['id']}",
            json={"title": demo.title, "notes": demo.notes},
        )
        for tag in demo.tags:
            alex.call("POST", f"/activities/{activity['id']}/tags", json={"name": tag})
        ids[demo.key] = activity["id"]
        print(f"  {demo.title} ({demo.days_ago} days ago)")
    seed_training_plans(alex, ids)


def seed_training_plans(alex, activity_ids):
    """Couch to 5K from the library, part way through week 4, and a plan of
    Alex's own run plans not started yet."""
    configs = {c["name"]: c["id"] for c in alex.call("GET", "/split-configs")["configs"]}

    def step(config, repeats, label):
        return {"split_config_id": configs[config], "repeats": repeats, "label": label}

    # The library's own Couch to 5K training plan (#313), started as it is.
    # A library without one (splits/ on main before #313) gets it built
    # from the library's run plans instead.
    c25k = next(
        (
            p
            for p in alex.call("GET", "/training-plans")["training_plans"]
            if p.get("read_only") and p["name"] == "Couch to 5K"
        ),
        None,
    )
    if c25k is None:
        c25k_steps = []
        for week in range(1, 10):
            if week in (5, 6):
                c25k_steps += [
                    step(f"Couch to 5K week {week} run {run}", 1, f"Week {week}, run {run}")
                    for run in (1, 2, 3)
                ]
            else:
                c25k_steps.append(step(f"Couch to 5K week {week}", 3, f"Week {week}"))
        c25k = alex.call(
            "POST",
            "/training-plans",
            json={
                "name": "Couch to 5K",
                "description": "Nine weeks from walking to running 5 km, three runs a week.",
                "steps": c25k_steps,
            },
        )
    alex.call(
        "POST",
        "/training-plans",
        json={
            "name": "10K base",
            "description": "Four weeks of easy miles with one quality session a week.",
            "steps": [
                step("Easy Z2", 3, "Week 1"),
                step("Steady 5K", 2, "Week 2"),
                step("Intervals 3 x 800 m", 2, "Week 3"),
                step("Long run", 1, "Week 4"),
            ],
        },
    )

    attempt = alex.call("POST", f"/training-plans/{c25k['id']}/attempts", json={})
    week = {s["label"]: s["id"] for s in c25k["steps"]}
    # Weeks 1 to 3 marked done (an attempt starts today, so they're dated
    # today too); week 4's first run is a jog too short for it, its second a
    # run that matched.
    ticks = [(week[f"Week {w}"], run, None) for w in (1, 2, 3) for run in (1, 2, 3)]
    ticks += [
        (week["Week 4"], 1, activity_ids["recovery-0"]),
        (week["Week 4"], 2, activity_ids["easy-0"]),
    ]
    for step_id, run, activity_id in ticks:
        alex.call(
            "PUT",
            f"/training-plan-attempts/{attempt['id']}/completions/{uuid.uuid4()}",
            json={"step_id": step_id, "repeat": run, "activity_id": activity_id},
        )
    print("  Training plans: Couch to 5K (week 4 next), 10K base")


def connect():
    """Signs in as the demo athlete, seeding a brand-new demo database first."""
    try:
        requests.get(f"{BASE_URL}/healthz", timeout=10).raise_for_status()
    except requests.RequestException:
        sys.exit(f"No server at {BASE_URL}. Start the throwaway stack: see docs/SCREENSHOTS.md.")
    admin = Api(*DEMO_ADMIN)
    if not admin.ok or admin.user["email"] != DEMO_ADMIN[0]:
        sys.exit(
            "This server isn't the throwaway screenshot stack, so it may hold real data. "
            "Start that stack: see docs/SCREENSHOTS.md."
        )

    users = {u["email"]: u for u in admin.call("GET", "/admin/users")}
    if ATHLETE[0] not in users:
        print("Seeding the demo database:")
        for email, name in (ATHLETE, FRIEND):
            users[email] = admin.call(
                "POST",
                "/admin/users",
                json={
                    "email": email,
                    "display_name": name,
                    "password": PASSWORD,
                },
            )
        seed_athlete(Api(ATHLETE[0], PASSWORD))
        friend = Api(FRIEND[0], PASSWORD)
        friend.call(
            "PUT",
            "/me/live-sharing",
            json={
                "live_sharing_paused": False,
                "live_viewer_ids": [users[ATHLETE[0]]["id"]],
            },
        )

    alex = Api(ATHLETE[0], PASSWORD)
    expected = {demo.title for demo in demos()}
    activities = alex.call("GET", "/activities?limit=200")["activities"]
    if not {a["title"] for a in activities} <= expected:
        sys.exit(
            "The demo account holds activities this script didn't make. Start a fresh "
            "throwaway stack: see docs/SCREENSHOTS.md."
        )
    # A seed that stopped partway leaves activities or Sam missing.
    shared = admin.call("GET", "/admin/users")
    if len(activities) != len(demos()) or FRIEND[0] not in {u["email"] for u in shared}:
        sys.exit(
            "The demo data is incomplete: an earlier seed stopped partway. Restart the "
            "throwaway stack (down, then up) and run this again."
        )
    return alex


# --- Shots ---------------------------------------------------------------------


def save(target, name):
    """Saves a page, or a locator cropped to that element."""
    target.screenshot(path=OUTPUT_DIR / f"{name}.png", animations="disabled", caret="hide")


def save_area(page: Page, locators, name, margin=8):
    """Saves the smallest area of the page holding every locator."""
    boxes = []
    for locator in locators:
        locator.scroll_into_view_if_needed()
        box = locator.bounding_box()
        scroll = page.evaluate("[window.scrollX, window.scrollY]")
        boxes.append(
            (
                box["x"] + scroll[0],
                box["y"] + scroll[1],
                box["x"] + scroll[0] + box["width"],
                box["y"] + scroll[1] + box["height"],
            )
        )
    left, top = min(b[0] for b in boxes) - margin, min(b[1] for b in boxes) - margin
    right, bottom = max(b[2] for b in boxes) + margin, max(b[3] for b in boxes) + margin
    page.screenshot(
        path=OUTPUT_DIR / f"{name}.png",
        full_page=True,
        animations="disabled",
        caret="hide",
        clip={"x": left, "y": top, "width": right - left, "height": bottom - top},
    )


def settle(page: Page):
    """Waits for map tiles and charts to finish drawing."""
    page.wait_for_load_state("networkidle")
    page.wait_for_timeout(800)


def open_activity(page: Page, alex, title):
    activity = next(
        a for a in alex.call("GET", "/activities?limit=200")["activities"] if a["title"] == title
    )
    page.goto(f"/activities/{activity['id']}")
    settle(page)


@shot
def activities(page, alex):
    page.goto("/")
    expect(page.get_by_text("Steady 5K").first).to_be_visible()
    settle(page)
    save(page, "activities")


@shot
def activity(page, alex):
    open_activity(page, alex, "Steady 5K")
    save(page, "activity")


@shot
def activity_splits(page, alex):
    open_activity(page, alex, "Intervals")
    save(page.locator("#splits-table"), "activity_splits")


@shot
def activity_charts(page, alex):
    open_activity(page, alex, "Steady 5K")
    save(page.locator(".card", has=page.locator("#chart")), "activity_charts")


@shot
def progress(page, alex):
    page.goto("/progress")
    page.select_option("#period_granularity", label="Week")
    settle(page)
    save_area(
        page,
        [
            page.locator(".card", has=page.locator(f"#{chart}"))
            for chart in ("period-chart", "trend-chart")
        ],
        "progress",
    )


@shot
def split_plan_editor(page, alex):
    plan = next(
        c
        for c in alex.call("GET", "/split-configs")["configs"]
        if c["name"] == "Intervals 3 x 800 m"
    )
    page.goto(f"/split-configs/{plan['id']}/edit")
    settle(page)
    save(page, "split_plan_editor")


@shot
def activity_hr_zones(page, alex):
    open_activity(page, alex, "Intervals")
    heading = page.get_by_role("heading", name="Heart rate zones")
    save_area(page, [heading, page.get_by_test_id("hr-zones")], "activity_hr_zones")


@shot
def activity_hr_targets(page, alex):
    open_activity(page, alex, "Easy morning loop")
    save(page.locator("#splits-table"), "activity_hr_targets")


@shot
def split_library(page, alex):
    page.goto("/split-configs/library")
    settle(page)
    save(page, "split_library")


@shot
def settings_paces(page, alex):
    page.goto("/settings")
    settle(page)
    save(page.locator("#paces"), "settings_paces")


def training_plan_id(alex, name):
    return next(
        p["id"] for p in alex.call("GET", "/training-plans")["training_plans"] if p["name"] == name
    )


@shot
def training_plans(page, alex):
    page.goto("/training-plans")
    expect(page.get_by_text("Couch to 5K").first).to_be_visible()
    settle(page)
    save(page, "training_plans")


@shot
def training_plan(page, alex):
    page.goto(f"/training-plans/{training_plan_id(alex, 'Couch to 5K')}")
    settle(page)
    # Weeks 3 to 5: the done week, the run that didn't match and the next run.
    week_3 = page.get_by_test_id("step").nth(2)
    week_3.evaluate(
        "card => window.scrollTo(0, card.getBoundingClientRect().top + window.scrollY - 16)"
    )
    save(page, "training_plan")


@shot
def training_plan_editor(page, alex):
    page.goto(f"/training-plans/{training_plan_id(alex, '10K base')}/edit")
    settle(page)
    save(page, "training_plan_editor")


@shot
def activity_training_plans(page, alex):
    open_activity(page, alex, "Easy morning loop")
    heading = page.get_by_role("heading", name="Training plans")
    save_area(page, [heading, page.locator("#activity-training-plans")], "activity_training_plans")


@shot
def live(page, alex):
    """Sam's run in progress, as Alex watches it. Started now and ended after,
    so it never lingers in the other images."""
    friend = Api(FRIEND[0], PASSWORD)
    demo = Demo("live", 0, 0, "running", RUN_LOOP, [(0, mps(5.6))], 3400, "")
    started_at = dt.datetime.now(dt.UTC) - dt.timedelta(minutes=20)
    points = track(demo, started_at)[::5]
    session_id = str(uuid.uuid4())
    friend.call(
        "PUT",
        f"/live/{session_id}",
        json={
            "activity_type": "running",
            "started_at": iso(started_at),
            "split_plan": STEADY_PLAN,
        },
    )
    elapsed = (points[-1][0] - started_at).total_seconds()
    km = [
        s for s in summary_json(demo, track(demo, started_at))["splits"] if s["distance_m"] == 1000
    ]
    try:
        friend.call(
            "POST",
            f"/live/{session_id}/points",
            json={
                "from_index": 0,
                "points": [
                    {
                        "t": iso(t),
                        "lat": lat,
                        "lon": lon,
                        "ele": round(ele, 1),
                        "accuracy": 4,
                        "speed": round(speed, 2),
                    }
                    for t, lat, lon, ele, speed, _, _ in points
                ],
                "metrics": {
                    "distance_meters": demo.distance_m,
                    "elapsed_seconds": elapsed,
                    "moving_seconds": elapsed,
                    "avg_speed_mps": demo.distance_m / elapsed,
                    "current_speed_mps": points[-1][4],
                    "splits": km,
                },
            },
        )
        page.goto("/?tab=shared")
        page.get_by_role("link", name=f"{FRIEND[1]}'s run").click()
        page.wait_for_url("**/live/**")
        settle(page)
        save(page, "live")
    finally:
        friend.call("DELETE", f"/live/{session_id}")


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("images", nargs="*", help="image names, without .png")
    parser.add_argument("--list", action="store_true", help="list the image names")
    args = parser.parse_args()

    if args.list or not args.images:
        print("\n".join(SHOTS))
        return

    unknown = set(args.images) - set(SHOTS)
    if unknown:
        parser.error(f"unknown images: {', '.join(sorted(unknown))}")

    alex = connect()
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    with sync_playwright() as playwright:
        browser = playwright.chromium.launch()
        context = browser.new_context(
            base_url=BASE_URL, viewport=VIEWPORT, locale="en-GB", timezone_id="Europe/London"
        )
        page = context.new_page()
        page.goto("/login")
        page.fill("#email", ATHLETE[0])
        page.fill("#password", PASSWORD)
        page.get_by_role("button", name="Sign in").click()
        page.wait_for_url(lambda url: "/login" not in url)
        page.close()

        # A page each, so a popup left open can't appear in the next image.
        for name in args.images:
            page = context.new_page()
            SHOTS[name](page, alex)
            page.close()
            print(f"docs/images/web/{name}.png")
        browser.close()


if __name__ == "__main__":
    main()
