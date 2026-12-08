# Wheel speed sensor (mobile): plan

Issue [#267](https://github.com/sjefferson99/simple-activity-tracker/issues/267). Builds on the
cadence sensor ([CADENCE-SENSOR-PLAN.md](CADENCE-SENSOR-PLAN.md), #266): same Bluetooth service,
same pairing and reconnect logic. Read [GPS-METRICS-PLAN.md](GPS-METRICS-PLAN.md) before changing
how the wheel and GPS share distance in `MetricsEngine`.

## Scope

Any Bluetooth Low Energy sensor using the standard Cycling Speed and Cadence service (`0x1816`),
read from the wheel half of CSC Measurement (`0x2A5B`): Wahoo RPM Speed, Garmin Speed Sensor 2,
and combo speed-and-cadence sensors. Rides only.

Not in this issue:

- **Indoor trainer rides with no GPS at all.** A ride can't start tracking without a first fix, and
  the server analyses a GPX by its positions. Both need their own design, so they get a separate
  issue.
- **The server using the wheel distance.** The phone records it (W8). Done in
  [#281](https://github.com/sjefferson99/simple-activity-tracker/issues/281): see "On the server" below.
- **Auto-calibrating the wheel size against GPS.**

## Decisions

| # | Decision | Why |
|---|---|---|
| W1 | A third sensor kind, "Speed sensor", paired, remembered, renamed and chosen between exactly like the cadence sensor (C1, C8-C12). Speedometer icon, green when in use. | One BLE controller to get right. A speed and a cadence sensor are usually two devices used together, so each kind keeps its own "in use". |
| W2 | Both CSC kinds decode every notification into a `CscReading` holding both halves (crank and wheel). A combo sensor paired as **either** kind feeds both features. Wheel speed comes from the speed sensor in use, else from a combo cadence sensor. Cadence comes from the cadence sensor in use, else from a combo speed sensor. | The issue asks for combo sensors to feed both. Pairing once avoids two connections to one sensor. |
| W3 | A sensor paired as one CSC kind is shown in the other kind's scan as "Paired as cadence sensor" (or speed) and can't be added again. | Two controllers connecting to one device would fight over its single connection. |
| W4 | Speed = wheel turns between notifications ÷ time between their wheel events (1/1024 s). The turn count is uint32 and the event time uint16, both wrapping. Turns are counted per connection from 0. More turns than 30 a second of phone time (a sensor reset wraps the counter backwards) are a glitch: not counted. Pure Dart, `core/speed/wheel_speed.dart`. | The standard CSC calculation. 30 turns a second is ~230 km/h. |
| W5 | 0 km/h once no turn has been counted for 3 s on the phone's clock, and the first turn after a stop reads 0. The turns still count as distance. | Same reasoning as C3. 3 s per turn of a 2.1 m wheel is under 2.5 km/h: walking the bike. |
| W6 | Wheel size per sensor (each is on its own bike), stored with the pairing (`wheel_mm`). Default 2105 mm (700×25c), set from common tyre sizes (700c 18-50c and 29", 650b/27.5" and 26", grouped by rim) or as an exact mm value (800 to 3000) on the sensor's screen. 26" doesn't stand in for 650b: it's a smaller rim, about 4% less per turn. A combo cadence sensor shows the setting on its screen too. | Distance is turns × circumference, so a wrong size is wrong by the same share. |
| W7 | **The wheel comes first.** On a ride, while the wheel sensor reports, its turns drive Distance, moving time (Avg) and Max speed, and its speed is the big readout. GPS segments credit nothing meanwhile, but GPS still records the route and elevation. Once the wheel has sent nothing for 5 s, GPS takes distance back from the wheel's last reading, so a dropout loses nothing. When the wheel returns, its count starts again from that reading. Details below. | A calibrated wheel is more accurate than GPS, and keeps going in tunnels and under trees. This is how bike computers behave. |
| W8 | Recorded per fix as two new GPX extensions, absent with no wheel sensor in use: `sat:wheel_distance`, the metres credited from the wheel so far this activity (cumulative, 2 dp), and `sat:wheel_speed` in m/s (3 dp). Golden in `contract/gpx/wheel-speed.gpx`. Older servers ignore both. No API change. | The phone's distance can differ from the website's GPS distance. Recording the wheel's figure now means rides keep it until the server follow-up uses it (the difference between two fixes' values is what the phone credited between them). |
| W9 | Runs and walks ignore a connected speed sensor. | It's on a bike. |
| W10 | A sensor's wheel data is used only once the wheel has turned on that connection. Until then GPS keeps the distance and the readout. | A combo sensor fitted without its wheel magnet, or with a stuck counter, sends wheel data that never moves. Taken at its word, it would hold a ride's distance at 0. |

## How the wheel and GPS share distance (W7)

`MetricsEngine.addWheel(WheelSample)` takes the wheel's latest reading. `LiveRunController` passes
it on every GPS fix and every 1 s tick. Turns are cumulative, so sampling the reading this way loses
nothing between samples, and feeding the same reading twice is ignored.

- **Covered stretch.** The engine keeps the stretch of phone time the wheel has accounted for: from
  the reading its count started at to its latest reading. A reading on the same connection, with
  no GPS credit since the previous one, credits (turns since the previous reading) × circumference.
  If the wheel turned, it also credits the time between the two readings as moving time.
- **Clocks.** Coverage is judged on the phone's clock: wheel readings are stamped when they arrive,
  and `addPoint` gets each fix's arrival time (`receivedAt`). GPS timestamps come from the
  satellites and can be seconds away from the phone's clock.
- **GPS segments.** A moving GPS segment credits only the part of it, by arrival time, outside the
  covered stretch. The part before the wheel's count started is credited at once. The part after
  the latest reading is held while the wheel was heard from within 5 s, because its next reading
  will cover that time. When the next reading comes, the held part is dropped. If the wheel stays
  quiet past 5 s, the held part and everything after it are credited to GPS (on the next fix or
  tick).
- **Restarts.** A reading starts the count again, crediting nothing, when it comes on a new
  connection, after GPS credited distance since the previous reading, after a pause, or with an
  implausible jump (more than 25 m/s plus 2 s of slack, the cycling plausibility cap).
- **Max speed** comes from the sensor's speed (capped at the plausibility limit), not from GPS
  segments, while the wheel covers them.

Known small losses, all under about a second of riding: the turns between a drop and the next
connection's first reading, and the first GPS part of a segment that straddles a restart.

## On the server (issue #281, analysis version 21)

The analyzer (`server/app/analysis/v1.py`, `_wheel_credits`) follows the phone from the GPX alone:

- Where two consecutive fixes both carry `sat:wheel_distance`, the step credits the difference
  instead of the GPS distance, and counts as moving time if the wheel turned. A step dropped for a
  GPS jump is still left out, so its bad position stays off the chart and split markers, but its
  wheel distance is added to the next kept step the wheel covers.
- The phone keeps writing an unchanged wheel distance while the sensor is connected but silent, and
  hands distance to GPS once the wheel has been quiet for more than 5 s. So a flat stretch of up to
  5 s credits nothing (the wheel covers it), and a longer one goes to GPS, the whole stretch.
- A step with a reading at one end only, or a difference that is negative or faster than the
  plausibility cap plus 2 s of slack, goes to GPS.
- Splits, best efforts, average speed and the chart's distance axis follow from the credited
  distance. The speed chart is still from positions.

Approximations: the server judges the 5 s on fix times rather than the wheel's arrival times, and
can't tell a stopped bike whose sensor still notifies (the phone credits nothing) from a silent
sensor (GPS), so a long stop is judged by GPS's moving gate, which credits a stationary bike
nothing in practice.

## Verify on a device

The emulator has no Bluetooth. Test with a Wahoo RPM Speed paired to a Wahoo ROAM v2 over ANT+, so
its one Bluetooth connection is free for the phone.

1. Connected devices → Speed sensor → Scan, spinning the wheel: the sensor is listed. Tap it: it
   connects, and the home-screen speedometer turns green.
2. Its screen shows km/h while spinning the wheel, 0 about 3 s after it stops, wheel turns,
   battery and wheel size. Set the wheel size to the tyre's.
3. Ride with the ROAM and the phone. Compare distance, average and max speed with the ROAM (both on
   the wheel: should be very close) and with a GPS-only reading of the same ride.
4. Ride through a tunnel or under heavy tree cover: distance keeps counting smoothly.
5. Take the sensor's battery out mid-ride: distance carries on from GPS with no jump. Put it back:
   the wheel takes over again with no double counting.
6. After the ride, the GPX has `sat:wheel_distance` and `sat:wheel_speed` on its fixes.
7. A combo sensor paired as the speed sensor also gives the Cadence tile; one paired as the cadence
   sensor also gives speed, with its own wheel size.
