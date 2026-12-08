# Cycling cadence sensor (mobile): plan

Issue [#266](https://github.com/sjefferson99/simple-activity-tracker/issues/266). Walk/run cadence
from the phone's accelerometer is [#253](https://github.com/sjefferson99/simple-activity-tracker/issues/253);
a wheel speed sensor on the same service is
[#267](https://github.com/sjefferson99/simple-activity-tracker/issues/267).

## Scope

Any Bluetooth Low Energy sensor using the standard Cycling Speed and Cadence service (`0x1816`),
read from CSC Measurement (`0x2A5B`): Wahoo RPM Cadence, Garmin Cadence Sensor 2 and others.
Crank data; the wheel half is #267 ([WHEEL-SPEED-SENSOR-PLAN.md](WHEEL-SPEED-SENSOR-PLAN.md)), where a combo sensor paired as either kind feeds both features. Cycling Power (`0x1818`) crank revs
are a possible later addition.

## Decisions

| # | Decision | Why |
|---|---|---|
| C1 | Pairs, remembers and reconnects exactly like the heart rate strap (D1-D5 in [HEART-RATE-PLAN.md](HEART-RATE-PLAN.md)). The connection logic moved to `core/ble/` and both sensors use it. | One reconnect loop to get right, and #267 builds on it. |
| C2 | Rpm = crank revolutions between two notifications ÷ time between their crank events (1/1024 s). Both counters are uint16 and wrap. Pure Dart (`core/cadence/`), unit tested. | The standard CSC calculation. |
| C3 | 0 rpm once the crank counter hasn't moved for 3 s on the phone's clock. The first turn after a stop reads 0, not a rate spanning the stop. Rates over 250 rpm are dropped as glitches (e.g. a sensor reset). | Sensors repeat their last values while the crank is still. 3 s = 20 rpm, slower than anyone pedals. Also covers a stop longer than the 64 s event clock. |
| C4 | No cadence (null) when the sensor isn't connected, and from a speed-only sensor. | "0" means stopped pedalling; nothing means unknown. |
| C5 | Rides only. Recorded per GPS fix as `gpxtpx:cad` in rpm; runs and walks keep the phone's own steps (#253) even with a sensor connected. | The server already reads, averages (non-zero only) and charts `cad` as rpm on rides. No API change. |
| C6 | Live "Cadence (rpm)" tile on rides while the sensor is connected, like the HR tile (D6). | |
| C7 | Home screen: the status button shows an icon per kind with any paired (heart; rotation arrows for crank cadence, coloured when in use: not a bike, which would read as the speed sensor, #267, which gets a speedometer); battery % only when one kind is paired, for space. The start-of-activity hint names whichever kind has none connected (cadence on rides only). | |
| C8 | Several sensors of each kind can be paired (heart rate too), e.g. a crank sensor on each of two bikes. The app connects to every paired sensor it can and uses whichever connects. | Saves moving sensors between bikes. |
| C9 | Two or more of a kind connected: a dialog asks which to use, listing each with its live bpm/rpm so the right one is easy to spot (spin your crank). A sensor already in use keeps recording until the user answers; "Decide later" keeps it. | A borrowed bike or a friend's strap must never silently replace yours, and a question mustn't cost a ride its data. |
| C10 | Choosing one (in the dialog, or "Use this sensor" on its screen) disconnects the others connected and sets them aside: not reconnected until picked, or until no sensor of that kind has been connected for 10 minutes. | Stops the same question repeating on a shared ride, without leaving the other bike's sensor ignored the next day. |
| C11 | Sensors can be renamed ("Road bike"). Pairings are stored as a list per kind; the one strap an older version remembered moves into it on first launch. | Two identical "RPM Cadence" sensors are otherwise indistinguishable. |
| C12 | Low battery (20% or less, straps too): a red warning card per sensor on the home screen before an activity (OK hides it until the next drop or launch), a battery alert icon on the status button, and red battery text on the sensor's list entry and screen. The last reading is kept with the pairing, so a sensor too flat to connect is still flagged. | A dead coin cell is easy to miss until a sensor won't connect. Never shown during an activity (D6). |

## Verify on a device

The emulator has no Bluetooth. Test with a Wahoo RPM Cadence paired to a Wahoo ROAM v2 over ANT+,
so its one Bluetooth connection is free for the phone.

1. Connected devices → Cadence sensor → Scan, turning the crank: the sensor is listed. Tap it: it
   connects, and the home-screen bike icon turns blue. Rename it (pencil on its screen).
2. The sensor screen shows rpm while spinning the crank, 0 about 3 s after stopping, and the
   battery.
3. Start a ride: the Cadence tile appears. Compare it with the ROAM over the ride.
4. A run with the sensor connected shows no cadence tile.
5. After the ride, the GPX has `gpxtpx:cad` on its fixes, and the web activity page shows average
   and max cadence in rpm close to the ROAM's.
6. With two sensors paired and both woken: the "Which cadence sensor?" dialog shows both rpms;
   spinning one crank picks it out. Choose it: the other shows "Not in use".
7. A sensor reporting 20% or less shows the red home-screen warning and the battery alert icon.
