# Heart rate strap support (mobile): plan

Issue [#243](https://github.com/sjefferson99/simple-activity-tracker/issues/243). Server side is
[#244](https://github.com/sjefferson99/simple-activity-tracker/issues/244), zones and max HR are
[#245](https://github.com/sjefferson99/simple-activity-tracker/issues/245).

## Scope

Any Bluetooth Low Energy strap using the standard Heart Rate service (`0x180D`): Wahoo TICKR,
Polar H9/H10, Garmin HRM-Dual/Pro, Coospo and others. Nothing is brand-specific. ANT+-only straps
and brand extras (running dynamics, Polar ECG) are out of scope.

## Decisions

| # | Decision | Why |
|---|---|---|
| D1 | The app connects to the strap itself; it is never paired in Android's Bluetooth settings. | Heart rate straps aren't meant to be system-paired, and most don't show up there. |
| D2 | `universal_ble` (BSD-3), behind `HeartRateService` in `core/heart_rate/`. | `flutter_blue_plus` moved to a non-open-source licence. Plugin types never leave `core/heart_rate/`, so swapping is one file. Pinned at 3.1.x: later versions clash with geolocator's Linux plugin over `dbus` (Linux-only, irrelevant to us, but blocks resolution). |
| D3 | The `0x2A37` parser is pure Dart, unit tested from raw bytes. | Same rule as `core/units`. |
| D4 | One paired strap (several since #266, see C8-C11 in [CADENCE-SENSOR-PLAN.md](CADENCE-SENSOR-PLAN.md)), remembered in secure storage, reconnected automatically with a backoff (5 s, 15 s, 30 s, then every 60 s). Start nudges an immediate attempt. | The strap only advertises while worn, so it comes and goes. |
| D5 | No Bluetooth permission prompt at launch. The prompt comes from tapping Scan. | Only people who use a strap should see it. |
| D6 | The heart rate tile shows only while a strap is connected. A drop mid-activity hides it, with no alerts or sounds. | User decision. |
| D7 | If a strap is paired but not connected, a small muted "Heart rate strap not connected" line shows under the status for the first 30 s of an activity (and while acquiring GPS). Nothing modal. | A subtle reminder at the moment it can be fixed; silent after that. |
| D8 | A reading older than 5 s doesn't count: the tile shows `--` and no HR is recorded. | The strap sends about one reading a second. |
| D9 | HR is recorded per GPS point in the GPX as the standard Garmin `gpxtpx:hr` (TrackPointExtension v1), and the namespace is declared only in files that have HR. | Strava, Garmin Connect and most tools read it. A new `sat:` extension would only be readable by our server. Files without HR are unchanged. |
| D10 | Nothing HR-related is sent to the server's API (upload summary, live points). | No API level change. The server reads HR from the GPX in #244. |
| D11 | Home screen: a heart icon on the right of the top bar is both the status (red heart + battery % connected, grey outline paired-not-connected, sensor icon when none) and the way into Connected devices. Also linked from Settings. | On the right so it can't collide with the centred Run/Walk/Cycle toggle. |
| D12 | When the heart rate tile adds a fourth row (running/walking), the tile grid takes more of the screen and the big speed/pace readout shrinks to fit. | Checked on an S23: otherwise the tile needs a scroll to see. Cycling has five tiles, so heart rate only makes a third row. |

## Layout

- `core/ble/` (shared with the cadence sensor since #266, see
  [CADENCE-SENSOR-PLAN.md](CADENCE-SENSOR-PLAN.md)): `ble_sensor_service.dart` (interface),
  `universal_ble_sensor_service.dart` (plugin), `ble_sensor_controller.dart` (paired sensor,
  connection, reconnect, latest reading, battery), `paired_sensor_store.dart`.
- `core/heart_rate/`: `heart_rate_measurement.dart` (model + parser) and `heart_rate_controller.dart`
  (the strap's service, characteristic, storage keys and decoding on top of `core/ble/`).
- `features/devices/`: Connected devices screen (scan and pick), strap detail screen (live bpm,
  skin contact, R-R intervals, energy, battery, signal, Reconnect, Forget), home-screen status button
  and start hint.
- `LiveMetrics.heartRate` (null = not connected) and `TrackPoint.heartRateBpm`, stamped in by
  `LiveRunController`, like the split verdict.

## Verify on a device

The emulator has no Bluetooth, so this needs a phone and a strap:

1. Connected devices → Scan, with the strap worn: it's listed with its signal. Tap it: it connects,
   and the home-screen heart turns red with a battery %.
2. The strap screen shows live bpm, skin contact Yes, R-R intervals and battery.
3. Start an activity: the HR tile appears. Take the strap off: within ~5 s it reads `--`, then
   disappears when the strap disconnects. Put it back on: it reconnects and the tile returns.
4. Start an activity with the strap off: the muted "not connected" line shows briefly, then goes.
5. Screen off for a few minutes mid-activity: HR is still recorded (check the GPX's `gpxtpx:hr`).
6. Kill and reopen the app with the strap on: it reconnects without prompting.

## Server (#244)

- HR is read per point from GPX `gpxtpx:hr` (TrackPointExtension v1 or v2), TCX `HeartRateBpm` and
  FIT `heart_rate`. Readings outside 20–250 bpm are dropped. TCX/FIT imports now keep HR when
  converted to GPX.
- `analysis.result` (`ANALYSIS_VERSION` 15) gains `heart_rate {avg_bpm, max_bpm}`, `avg_hr_bpm` on
  every split and `hr_bpm` on every series sample, all only for activities with HR. Averages are
  time-weighted on the elapsed clock, so pauses don't count. `activity_analyses.avg_hr_bpm`
  copies the average for the activity list and the Progress trend.
- Strava re-import (`update_existing`, API level 5): an activity already imported gets its GPX
  replaced and is reanalysed only if the new file has at least as many points and more HR or
  altitude readings. Title, notes, tags and type are kept, and the replaced file is deleted after
  the import commits.
- Web: avg/max HR tiles, an HR line on its own axis on the chart, an Avg HR splits column, avg HR
  in the activity list, and an "Average heart rate" option on the Progress trend.

## Zones and max HR (#245)

- **Zones**: the standard five, as % of max HR: Z1 50–60, Z2 60–70, Z3 70–80, Z4 80–90, Z5 90+.
  A reading is in the highest zone whose floor (`max × pct / 100`) it reaches; below Z1 is
  "zone 0". Whole-bpm ranges round each floor up, so they never overlap. Pure code on both sides,
  kept in step: `mobile/lib/domain/tracking/heart_rate_zones.dart` and
  `server/app/analysis/hr_zones.py` (same test cases), same colours (grey, blue, green, amber, red).
- **Max HR**: optional. Unset, it defaults to the highest heart rate *held* in the past year:
  each activity's `heart_rate.peak_bpm` is the maximum of a 10 s rolling median (at least 3
  readings), so a strap's brief spike (poor contact, static) never becomes a max HR the way
  `max_bpm` can. Max HR doesn't change with fitness and only declines slowly, so a year is long
  enough to include a real maximal effort and short enough to follow age.
  `activity_analyses.peak_hr_bpm` copies it, so the default is one `MAX()`.
- **Sync**: `GET/PATCH /api/v1/me/settings` (API level 6). The app keeps its value on the phone
  first and sends it (queued while offline, like the live-sharing setting); the server's value
  wins on a refresh unless a phone change is waiting. Older servers: kept on the phone, no
  recorded max. Editable on the web too (Settings → Heart rate zones).
- **Time in zone is worked out when an activity is viewed**, not stored: `ANALYSIS_VERSION` 16
  adds `heart_rate.seconds_by_bpm` (time at each whole bpm, on the elapsed clock), which zones are
  summed from for whatever max HR is set now. Changing max HR re-zones every activity at once, and
  editable zone bands (#248) need no re-analysis. A shared activity shows the owner's zones.
- **App**: the HR tile shows "Zone n" under the bpm and is tinted the zone's colour (stronger than
  the split verdict tint, since here the colour is the information). No zone without a max HR.
- **Web**: activity page, a time-in-zone bar and table, and the chart's HR line coloured by zone
  (a uPlot gradient with hard stops at the zone floors); Progress → Records, the past-year max.
