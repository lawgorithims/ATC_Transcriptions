# Testing the engine listener on a real airplane

The engine listener finds the RPM of a piston engine from the sound in the cabin, compares the two mags in a mag check, and points out rough running. In a test build it can also listen in flight and say when the engine sounds different from earlier in the same flight ([ENGINE_IN_FLIGHT.md](ENGINE_IN_FLIGHT.md)). Its limits come from simulated engines. A test build of Obelisk has it, together with a recorder and the runs of a day at the airplane, so that the limits can be checked against real ones.

An Obelisk for the App Store has none of this and never asks for the microphone.

## The switch

One variable makes the difference when the Xcode project is generated:

```bash
OBELISK_ENGINE_TEST=YES ~/.xcodegen/xcodegen/bin/xcodegen generate
```

It adds `engine-test.yml` to `project.yml`: the conditions `OBELISK_ENGINE_LISTENER` and `OBELISK_ENGINE_RECORDER`, and the text that asks for the microphone. Without it, or with `NO`, there is no listener. `Tools/ship_testflight.sh` asks for a choice every time, checks it in the finished archive, and marks a test build so that only internal testers can get it (`RELEASING.md`).

## Where it is in the app

- **Settings, Aircraft, Engine sound**: "Mag check" and "Sound" for each aircraft with "Engine & prop" details.
- **Settings, Aircraft, Engine test**: is the device ready, the runs of the day in order, and the recordings.
- **The aircraft menu in the flight-plan bar**: "Mag check" for the filed aircraft, and "Engine test".
- **Settings, Aircraft, Engine in flight**: off, a list after landing, or a warning in flight. It is off until the pilot chooses.

On the ground, only the runs under Engine test are recorded. Each run says so before it starts, and a bar at the bottom of the screen says so while it is recorded. On a mag check or a sound screen outside a run, the same bar says "Not recorded".

## Rehearse at home

[`Tools/engine_practice/index.html`](../Tools/engine_practice/index.html) is a simulated airplane for a loudspeaker. Open it in a browser on a computer, put the iPad about a foot from the loudspeaker, and do "Try it at home first", "Steady engine" and one mag check with it. The page is the throttle, the mag switch and the tach, and it can have a fault. In Engine test, choose PRACTICE from the list of airplanes: it has the numbers of the page's first engine. The list of the day keeps each airplane apart, so nothing of the rehearsal counts at the airport.

This is the only test of the real microphone against a known RPM, so do it before the drive to the airport:

1. From 1500 RPM up, the RPM in the app follows the tach on the page within 1%. With the Rotax it does so at every setting. With the other engines it can show twice as much at 1000 and 1200 RPM: that is known.
2. The mag check finds what the page says it should find.
3. "Share all" brings the recordings to the computer, and `bash ios/Tools/engine_replay/replay.sh <the zip file>` reads them there.

A practice engine says nothing about how well the listener hears a real one.

One more thing to measure at home, because no simulator can: the battery. The goal is 3% an hour on top of the screen.

1. Turn on Settings, General, Battery diagnostics, and set Auto-Lock to Never in the device's Settings app. Unplug the iPad, and set the screen as bright as in the cabin.
2. Leave "Sound" open for two hours. Note the percentage in the status bar before and after.
3. Do the same two hours with "Sound" closed and the Notes tab on the screen. The difference is what the listener takes. Not on the Settings page: the map is drawn behind it, and behind "Sound" it is not.

The percentage moves in steps of one, so an hour is too short. With "Sound" open, the battery log has the word "engine" in every minute. In flight it has it in about every fourth in steady cruise, and in most of them after takeoff and after each change of RPM: it is written once a minute, and the microphone is on for 8 seconds at a time.

## What the testers read

For "What to Test" in TestFlight:

```text
This build can listen to your engine during the run-up. It compares the two mags and shows why it flagged something. Its limits come from simulated engines, and this test is there to find out whether they are right. Your tach and your POH decide, not Obelisk.

WHERE
Settings, Aircraft, Engine test. Or tap your aircraft in the flight-plan bar.

AT HOME
1. Turn off automatic updates for Obelisk in TestFlight. Another build can take these pages away.
2. Add your airplane with its "Engine & prop" numbers. With a wrong number, every reading is wrong.
3. Open Engine test, allow the microphone, and do "Try it at home first".

AT THE AIRPLANE
1. Read "Before the engine starts" while the engine is off.
2. Do your normal run-up first. If it finds something, stop there.
3. Do the runs in order: about 12 minutes with the engine running, on the ground only, with a second person.
4. After shutdown: Recordings, Notes. Write down what your tach showed. Then "Share all".

IN FLIGHT (only if you want to)
1. Settings, Aircraft, Engine in flight: choose "List after landing" for the first flights. Nothing on the screen changes in flight, except that the orange dot of the microphone comes and goes.
2. Keep Obelisk on the screen, put the device where it stays, and fly as always. It begins by itself after takeoff. On battery, set Auto-Lock to Never in the Settings app: when the screen goes dark, nothing listens. On a charger the screen stays on by itself.
3. After landing, look at the list. If it noticed something and nothing was wrong, that is what we need to know: Recordings, the flight, Share.
It compares the engine only with itself in the same flight. It misses many problems, and nothing noticed does not mean that the engine is fine.

RECORDINGS
On the ground only the test runs are recorded, with all voices in the cabin, so ask everyone on board first. The recordings stay on your device until you share or delete them. Share them the same day, and before the next update.
```

## The evening before

- In TestFlight, turn off automatic updates for Obelisk. A build without the listener has the same name, and it would take the test runs away.
- Open Settings, Aircraft: "Engine test" has to be there, with your aircraft and its "Engine & prop" numbers.
- Charge the device. Let all chart downloads finish: a device that is hot from them pauses the listener.
- On the page Engine test, allow the microphone.
- Connect your headset before a run and not during it. A new audio device interrupts the microphone, and the check starts over.

## At the airplane

The page leads through it, with instructions before each run. About 12 minutes with the engine running, two people. What the first day is for:

- **Is the RPM right?** The steady run, at five settings, against the tach.
- **Does a healthy engine get a false finding?** Three mag checks, with the device in three places. Wait two seconds after each check mark before you turn the switch: a drop that is read while RPM still falls comes out a little too small, on average by 3 to 7 RPM and more on a geared engine.
- **How loud is the cabin without the engine?** The last run.

One healthy airplane cannot say how well a fouled plug is found. Never foul a plug or take off a lead for a recording. Before the limits for roughness in `MagCheckAssist.swift` change, there have to be about 10 airplanes with three places each.

## In the air

Flying with it needs no plan and no second person. What the first flights are for:

- **Does it notice something when nothing is wrong?** Every such flight is worth more than any other, so share it, with a note about what was going on: a new power setting, rain, an open vent, the device moved, somebody talking.
- **Can the engine be heard at all?** After landing, the flight says how often the engine was compared with itself. "The engine was heard in only" so many "looks at the sound" on a healthy airplane means wrong engine details or a bad place for the device.
- **What does it cost?** The battery per hour with "List after landing" and without, on two similar flights. Watch the map when the orange dot of the microphone appears: it must not stutter.
- **What does the headset do?** With a Bluetooth or cable headset connected to the device, listen for clicks when the dot comes and goes.

Choose "Warn me in flight" only after a few flights with the list, and never fly differently because of it: the gauges and the POH decide. Never cause a fault for a test.

## The recordings

In the app under Recordings, with Share, also in a later Obelisk without the listener. With a cable, the Finder on a Mac shows them too: the device, Files, Obelisk, "Engine recordings". They are in no backup, so share them the same day. One folder for each recording:

- `sound.wav`: the sound as the microphone gave it, one channel, 16 bits.
- `log.jsonl`: first the app and its source, the device, the engine and which run it is; then each tap, each reading, what the screen said, and the result.
- `notes.json`: what the pilot noted after shutdown.

`problems.txt` next to them lists the times when nothing could be recorded, with the reason. To play a recording through the listener on a Mac, see [`../Tools/engine_replay`](../Tools/engine_replay/README.md).

A flight has `log.jsonl`, with the numbers of each look at the sound, the altitude and the speed, but no sound and no position, and `notes.json` once the pilot noted something. It is there for as long as the pilot keeps it.

The runs on the ground hold everything that was said in the cabin, and all of them the tail number and the time. Do not put them into this repository: it is public.
