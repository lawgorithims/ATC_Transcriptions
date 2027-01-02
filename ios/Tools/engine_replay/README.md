# Replaying engine recordings

A test build of Obelisk (`ios/docs/ENGINE_TEST.md`) can record what the engine listener hears. This tool plays such a recording through the engine listener of this checkout. It answers two questions: what did the app make of a real engine, and what does changed code make of the same sound?

Of a flight there is no sound, only the numbers that the watch got. The tool gives them to the watch of this checkout: see [A flight](#a-flight).

```bash
bash ios/Tools/engine_replay/replay.sh ~/Downloads/"2026-12-30 14.32.05 N12345 mag check.zip"
```

It takes recording folders, folders with several of them, and the zip files that the app shares. The first run compiles the listener, which takes about 20 seconds.

| Option | What it does |
| --- | --- |
| `--windows` | Prints every single reading |
| `--taps "both 5, left 14, both 23, right 32, both 41"` | Plays the sound as a mag check with these taps, in seconds from its start. One recording of a steady engine then stands for many mag checks, and nobody has to turn a switch for them |
| `--engine "cylinders 4, blades 2, gear 1, engines 1, mags 2"` | Corrects what the pilot entered. Each of the five can be left out. `mags` is 1 with one electronic ignition, and 0 with two |

## What is in a recording

| File | What it holds |
| --- | --- |
| `sound.wav` | The microphone as it came: its first channel, 16 bits, at the hardware's rate |
| `log.jsonl` | One JSON object per line. The first one says which airplane, device, microphone and app version, and which run of the test it is (`EngineRecording.Header`). The others say what the pilot tapped, what the listener read, what the screen showed, and the result (`EngineRecording.Event`) |
| `notes.json` | What the pilot noted afterwards (`EngineRecording.Notes`) |

Beside the recordings, `problems.txt` has a line for each time that a screen was open and nothing could be recorded.

In the log, `t` is in seconds of `sound.wav`. `taken` is how many samples at 4 kHz the listener had taken by then. The replay goes by `taken`, so the same code gets the same sound in the same portions, whatever the size of the blocks that the hardware delivered. It then reads the same, apart from the last digit: the file has 16 bits for each sample, and the app had more. In a very quiet recording, such as the one with the engine off, it can be more than the last digit.

Two kinds of holes are possible, and the log names both. `lost`: the app did not get to run for more than 8 seconds, so the sound is missing in the file, but the listener's clock went on. Readings right after it can differ a little. `gap`: the hardware itself dropped sound. The listener never got it either, so the readings are the same. After half a second or more of it in one piece (`isHole`), the listener forgets what it heard and a mag check starts over, and the replay does the same.

## What the table says

Each line goes from one tap to the next.

| Column | Meaning |
| --- | --- |
| `read` | The reading that got the check mark |
| `RPM`, `+/-` | The middle value and the spread of the settled windows. A steady engine stays well inside `MagCheckAssist.steadySpanRPM` |
| `confidence` | How clearly the engine stands out. Below `EngineWindowState.minConfidence` a window does not count |
| `between` | The level of the lines that a rough cylinder raises, against the firing lines. The mag check has a finer measure of its own, which is printed as "LEFT rise" and "RIGHT rise" below the result |
| `clipped` | Windows in which the microphone was overdriven. They do not count for roughness |

"This code reads all N windows the same" means that every window, and every reading that got a check mark, came out as it did in the app. Otherwise a second table shows what this code makes of the sound. A changed limit does not show there, but in the two results below.

Below the result, each number stands beside its limits, or beside the reason why it is not judged. "At other moments" is what the same code gets when it looks at the same sound 0.1 to 0.4 seconds later. iOS decides when an app gets to run, so this much is chance, and no limit can be set finer than that.

## A flight

When the pilot lets the app listen in flight, a test build keeps a log of it (`EngineFlightLog`): the numbers of each look at the sound (8 seconds of it, about every half minute), the altitudes that the watch took, the speed over the ground, when the device was moved, and what the watch noticed. No sound and no position. The tool gives these numbers to `EngineWatch` again and prints what it noticed in the app and what it notices now.

The numbers were measured in the air, with the engine details of that day. So `--engine` with other cylinders or another gear does not show what the app would have noticed with the right details, and the tool says so.

With unchanged code both are the same. After a change of the limits, the flights in which nothing was wrong are the ones to look at first: every notice in them is a false one. `--windows` prints a line for each look.

## A second opinion on the RPM

```bash
python3 ios/Tools/engine_replay/rpm_check.py <recording folder> ...
```

This script gets the RPM by another method, straight from the sound file and without the app's code. It does not know the engine's cylinders, blades or gearing, so it can show when the listener took one tone for another. Where the two disagree by 1% or more, look at the sound itself. It needs numpy.

It measures against a steady stretch of the same recording, and it takes the RPM of that stretch from the app. So it cannot find a mistake that is in the whole recording, such as a wrong number of cylinders: the two then agree, and only the tach shows it.

## For a change to the limits

Play all recordings before and after the change, and compare. A limit that suits one airplane proves little, and five checks in the same seat of the same airplane are close to one: the place of the device matters as much as the airplane. Look first at the recordings on which the tach or the pilot's notes and the app disagree.
