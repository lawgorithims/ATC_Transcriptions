# Listening to the engine in flight

A test build of Obelisk can listen to the engine in flight and say when it sounds different from earlier in the same flight. It is off until the pilot chooses "List after landing" or "Warn me in flight" (Settings, Aircraft, Engine in flight). An Obelisk for the App Store does not have it.

It was tried on simulated engines only. No real engine, microphone or cabin has been heard yet.

## What it may say

It hears that something changed, never what it is. So:

- It says what it heard and since when, and sends the pilot to the gauges and to the POH. It never says what is broken, that the engine failed, or that it is fine.
- There is no all-clear. "Sounds as before again" was tried and taken out: in 6 of 10 simulated flights with a warning it came while the fault was still there.
- A notice is one banner and one soft sound. It stays until the pilot taps OK, also when they were in another app for up to an hour or iOS has ended Obelisk meanwhile. It waits up to two minutes while the airplane is below 700 ft above the ground, and can be muted for the flight. Nothing in the app is switched off because of it.
- Its silence must not pass for good news. When nothing has listened for two minutes, a banner says so and why. It says so too when it listens and has hardly heard the engine for some minutes, when no airplane is filed and the hangar does not have exactly one with engine details, and when it cannot listen to the one that is filed: without engine details, a helicopter, a twin. This last is said once for each airplane, until it was listened to after all. Any other reason comes up again after OK in the next flight or when iOS had ended Obelisk, and in the same flight only when it had listened well for half an hour in between. A flight in which nothing was compared says so, and that this says nothing about the engine. Only a flight without GPS speed is given up without a word: once the speed has been gone for ten minutes and about ten looks in a row heard no engine, after an hour in which nothing could listen, or after two hours. An iPad at home looks the same. Listening begins again by itself when the speed is back.
- Real engine trouble is rare: about once in 7,000 hours or more. Even with one false warning in 1,000 hours, most warnings are false. No text may push a pilot into a hasty landing.
- It misses many problems, and the app says so on every page that reports.

## How it listens

After takeoff (45 knots and 200 ft above the ground, or a minute at 80 knots, because in a narrow valley the height reads far too low; where the height is not known, 45 knots are enough) it takes 8 seconds of sound, a "look", every 32 seconds. In the first two minutes, and while the engine cannot be heard or RPM is moving, it is one every 16 seconds. While it learns a new RPM or something is suspicious, one follows the other without a pause: for five minutes at most for each of these two reasons, and then not again for ten, or until one look comes without the reason, as often after a change of RPM or from climb to level. A sound that gets clearly louder than all that was suspicious before starts the five minutes anew. One that was told and goes on is no reason. In steady cruise the microphone is on for a quarter of the time, in rough air and while RPM is changed again and again for two thirds or more. No sound is kept. It does not listen in the background, during live transcription, on a low battery, in Low Power Mode or on a hot device.

1. **RPM** (`RPMFinder`, `RPMTracker`): every RPM the engine can have is tried on four windows of the look, and the one that fits best on average wins. An RPM near that of the last looks needs less proof: a stopped cylinder or a loud prop can make a wrong RPM fit as well as the right one for a moment. In 115,000 looks at simulated engines RPM was right in 99.5% of those at a healthy engine in normal flight and wrong in 0.4%. With a fault it was 97% and 2%, and with the throttle well back 92% and 6.5%. In the rest it found none.
2. **The crank's angle** (`CrankComb`): RPM alone is too coarse. The phase of the firing tones gives the angle of the crank at every moment of the look, and every tone is averaged along it. What is not in step with the crank averages out: wind, voices, another engine.
3. **The look** (`EngineLook`): the strength and phase of each tone at half orders of RPM, the noise beside it, and how much RPM jumps from one quarter second to the next. A jump counts only as far as the firing tones agree on it: when the crank really jumps, all of them do. A fan, a voice or a vent close to one of them moves that one alone, as a rule (one exception is under "What it cannot do"), and then about half of it or less counts. With only one tone above the noise nothing is said about the rhythm. It is measured twice, and the first result counts, but never for more than twice the second. The first time it follows RPM as it was read, the second time a smoothed curve of it: one misread window makes a healthy engine look uneven in one of them only. The second time it also looks through softer windows, because the tones of a propeller behind a gearbox can lie close beside the firing tones. In the cruise of a geared diesel a loud one moved two of them in step, and a crank that turned evenly looked as uneven as one with misfires. When one of the two has only one tone left, nothing is said either. Tones that the wind drowns are left out of every mean.

A healthy four-stroke is quiet between its beats. When one cylinder stops, the tones between the beats become about as strong as that cylinder's share of the beat. That strength is the unit in which `EngineWatch` thinks: 1 = as when one cylinder has stopped.

A cylinder fires in every second turn, so it fills the tones at half orders and those at whole ones. A loose part that is hit once a turn leaves the half orders alone, and a passenger who sits down in front of one exhaust the whole ones. Both kinds have to change, or it is no cylinder. Only after RPM fell are the half orders enough: RPM is a proof of its own.

## What it asks

`EngineWatch` compares each look only with earlier looks of the same flight. It has two levels of proof: a *notice* interrupts the pilot, a *hint* only goes to the list after landing.

| Question | What it finds | Notice | Hint |
| --- | --- | --- | --- |
| Does RPM jump more than in nearly all looks of the last 20 minutes at about this power? | Misfires, a plug that fires now and then, water in the fuel | yes | yes |
| Level flight: does it jump three times as much as nearly all of the flight, at any power? | Hard misfires, which make the engine so quiet that it sounds throttled back | yes | no |
| Is there a new pattern between the beats? | A cylinder that does less | yes | yes |
| Are the tones between the beats louder than before at this RPM? | The same | no | yes |
| Fixed pitch: did RPM drop, and are these tones louder since then, also against the rest of the flight? | A cylinder that stopped | yes | yes |
| Are those tones louder than at almost any time in this flight? | The same | yes | yes |
| Fixed pitch, level: does RPM slip for minutes? | Carburetor ice, a creeping throttle | yes | no |
| Fixed pitch, level: does RPM lose a twentieth within seconds and come back to the same value, three times in a quarter of an hour, or in five looks in a row? | A cylinder that stops now and then: a valve that sticks, a plug, water in the fuel | yes | no |
| Constant speed, level: does RPM swing by a fortieth within seconds, in five looks in a row? | A cylinder that cuts in and out, an engine that surges, a governor that hunts | yes | no |

What keeps it quiet, in every question:

- The first two minutes are not judged.
- After a notice it says nothing for three minutes, because the pilot tries carburetor heat, another tank or the mixture then. What is wrong at their end is told then.
- What a notice was about is part of the engine's sound from then on, and a new fault some minutes later is still told. The same thing is told again only when it is news: uneven running and a sound between the beats, when they got clearly worse, or were gone or much weaker for 20 minutes; RPM that slips on or slips again, after a further loss of about the same size; and RPM that drops and comes back, or swings, when that was gone for about 15 minutes. When a sound between the beats begins at another RPM, or after the device was moved, nobody can know whether it is the one that was told: it is told once more, and after that it only goes on the list. In the list after landing, hints that are alike stand once in half an hour.
- "Level" holds for the last minute and a half, and needs the height for at least a minute of it. For very uneven RPM, drops and swings it has to hold for the last half minute too: a descent that has just begun hardly shows over the longer time.
- RPM swings or drops only when it can be read clearly. In heavy rain or a loud cabin each part of a look can seem to have another RPM.

And in those that compare the sound with earlier looks:

- A few minutes say little about what is usual. So a new pattern, and tones louder than at almost any time before, need more proof until the earlier looks reach over ten minutes, and much more while these reach over less than two and five. Before two minutes nothing is called the loudest. For the pattern only the looks at this RPM count, for the loudest tones all of the flight: as long as these are too few also the ones that still wait for a verdict (see the next point), unless they were about as loud. Where RPM fell, tones louder than at almost any time need more as well, about half as much. Uneven RPM needs only a number of earlier looks. What begins before is not told later either: it becomes the usual sound.
- Each doubtful look waits by itself. It is settled by a look that could have shown the same and does not: at about the same RPM, in the same place, in the same kind of flight (climb, level, descent) and with no more noise. A pilot who feels something tries another RPM, and how the engine sounded there before is not known, so that settles nothing. Nor does a look that comes too long after RPM fell to say whether the sound changed with it. Where only the rhythm was in doubt, and always on a radial, a good look at any RPM is enough. While noise covers the tones, nothing is settled and nothing waits. What was not told after 15 minutes of listening under the same conditions is learned as part of the usual sound. But only 64 looks can wait. A loose part that rattles at many RPMs, in climb and in level flight, fills that list before any of them has waited so long. It is then never learned, the microphone is on for half of the time or more, and a cylinder that stops is still told.
- Tones are compared at the same RPM and from the same place of the device, except where the question is whether they are louder than at almost any time in the flight, or since RPM fell. The motion sensor says when it was moved; a move that it misses shows in the pattern of the beat itself. In a new place nothing counts as louder than before until five looks are known from there, and all of them are learned. The evenness of RPM is compared across places too, because it hardly depends on them.
- An engine that is 10 dB quieter than usual is most likely throttled back: it is neither judged nor learned, and its RPM is left out of the picture. When it stays like that for 12 looks and five minutes, it is learned anew, because something may lie on the microphone. When three looks in a row are about as loud as before again, the throttle was back after all: what was learned meanwhile is dropped, and the looks from before count again. But an airplane that stays level needs its engine, so very uneven RPM is judged there all the same, unless the engine is at idle and rising air carries the airplane. It knows an idle because it reads twice its RPM, so that every second beat lies halfway between two of those that it expects, or because it is 18 dB quieter than usual.
- A look in which the throttle was moved is not compared. When RPM never rests, the card says so, and not that it compares.

The limits are in `EngineWatch.Limits`, `Limit` and `Proof`, those of the comparison in `LookCompare`, and those of RPM in `SlowLoss` and `RPMDips`, most of them with the reason.

## Engines

Four to nine cylinders, direct drive or geared, two to four blades, gasoline or diesel.

- **Twins** are not offered. Two engines sound like one, and it found only about one stopped cylinder in 20.
- **Radials**: only uneven running and RPM. With an odd number of cylinders the beat has too few tones to compare the rest.
- **Two-strokes** are not supported.

## How it was tested

Only on simulated flights, with the app's own code. There are 42 airplanes: 28 that the limits were set with, and 14 that nothing was ever set with. Every flight has its own cylinders, exhaust, cabin, weather and pilot, and its own place for the device. After the last change to the rules 14,533 flights were flown that no version had flown before, and no rule was changed after them. A real cabin is odder than any simulation, so expect more false warnings in real flights, and fewer faults found.

**Warnings without a reason.** Only the time before a fault counts.

| Flights | Number | Hours | Flights with a false notice | Flights with a false hint |
| --- | --- | --- | --- | --- |
| The 28 airplanes that the limits were set with | 5,810 | 4,118 | 1 | 13 |
| The 14 others | 1,920 | 1,276 | 1 | 6 |
| The motion sensor misses every move of the device | 965 | 1,026 | 2 | 3 |
| The pilot entered the wrong kind of propeller | 386 | 410 | 1 | 3 |
| A loud cabin or a faint engine | 676 | 712 | 1 | 2 |
| A quiet cabin | 290 | 303 | 0 | 0 |
| The first 15 minutes, with everything that pilots and weather do three times as often | 1,820 | 455 | 0 | 3 |
| Hard flying, 36 kinds | 919 | 1,115 | 4 | 4 |
| Other wrong engine details, 11 kinds | 300 | 318 | 1 | 1 |
| Odd sounds in the cabin, 13 kinds | 395 | 418 | 2 | 4 |

In normal flying (the first two lines) that is 2 false notices in 5,393 hours, one in 2,697. With 95% certainty it is no more than one in 857 hours. With the next four lines it is 6 in 7,844 hours. In hard flying, with wrong details and with odd sounds it is one in 264 hours.

**What it finds.** The share of the flights in which the pilot is told before landing. The faults begin after at least four minutes of cruise.

| Fault | Four cylinders | Six or eight | Rotax | Radial | All | With the list after landing | Half of them within |
| --- | --- | --- | --- | --- | --- | --- | --- |
| One cylinder stops | 46% | 35% | 25% | 0% | 33% of 240 | 41% | 63 s |
| One cylinder does half of its work | 15% | 2% | 12% | 0% | 8% of 240 | 14% | 74 s |
| 6 to 20% of the firings fail, in all cylinders | 80% | 79% | 42% | 39% | 70% of 240 | 80% | 84 s |
| 20 to 50% of them fail | 80% | 64% | 46% | 52% | 66% of 240 | 70% | 67 s |
| One plug fires only now and then | 66% | 27% | 29% | 3% | 38% of 240 | 50% | 76 s |
| One cylinder comes and goes | 33% | 33% | 25% | 21% | 30% of 240 | 35% | 385 s |
| One cylinder is out for a while, then works | 15% | 25% | 11% | 0% | 15% of 156 | 19% | 60 s |
| One cylinder is out for some seconds, again and again | 87% | 58% | 78% | 46% | 69% of 332 | 70% | 76 s |
| A valve sticks, and costs more than its cylinder | 32% | 38% | 12% | 0% | 28% of 323 | 32% | 65 s |
| Carburetor ice | 67% | 69% | 68% | 52% | 66% of 231 | 71% | 409 s |
| The throttle creeps back | 32% | 33% | 40% | 20% | 31% of 147 | 32% | 555 s |
| A governor hunts | 0% | 0% | 75% | 0% | 6% of 160 | 8% | 219 s |
| One of the two carburetors of a Rotax |  |  | 5% |  | 5% of 160 | 6% | 308 s |
| A magneto dies | 0% | 0% | 0% | 0% | 0% of 147 | 2% |  |
| Short coughs | 0% | 4% | 0% | 0% | 1% of 156 | 1% |  |
| Fuel runs out | 0% | 0% | 0% | 0% | 0% of 156 | 0% |  |

In 585 other flights the pilot notices the fault too and changes the power right after it began. Then a stopped cylinder is told in 19%, misfires in 55% and hard misfires in 59%.

**Early in the flight** there is little to compare with. A cylinder that stops in the third to fifth minute after the start of the takeoff is told in 14% of the flights, in the sixth and seventh in 44%, in the eighth and ninth in 55%, in the tenth to twelfth in 49%, and later in the cruise in 38% (all without radials).

**By engine.** All flights of the first six lines of the first table, and the faults of the second.

| Engines | Kinds | Hours | False notices | A cylinder stops | Misfires | Hard misfires | One plug | Carburetor ice |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Small fours, fixed pitch | 7 | 1,266 | 1 | 20 of 40 | 33 of 40 | 33 of 40 | 28 of 40 | 57 of 85 |
| O-320 and O-360, fixed pitch | 2 | 486 | 0 | 6 of 10 | 8 of 10 | 9 of 10 | 7 of 10 | 16 of 24 |
| IO-360 and IO-390, constant speed | 5 | 850 | 1 | 11 of 27 | 23 of 27 | 24 of 27 | 17 of 27 |  |
| Diesels | 2 | 450 | 1 | 2 of 8 | 4 of 8 | 2 of 8 | 4 of 8 |  |
| Sixes, fixed pitch | 6 | 877 | 0 | 10 of 36 | 29 of 36 | 18 of 36 | 11 of 36 | 50 of 72 |
| Sixes and eights, constant speed | 10 | 1,833 | 2 | 24 of 62 | 48 of 62 | 45 of 62 | 15 of 62 |  |
| Rotax, fixed pitch | 2 | 511 | 1 | 2 of 11 | 2 of 11 | 4 of 11 | 5 of 11 | 17 of 25 |
| Rotax, constant speed | 2 | 332 | 0 | 4 of 13 | 8 of 13 | 7 of 13 | 2 of 13 |  |
| Radials | 6 | 1,240 | 0 | 0 of 33 | 13 of 33 | 17 of 33 | 1 of 33 | 13 of 25 |

Every version looked better on the flights that it was made with than on new ones. Versions before this one gave a false notice once in 71, 382, 515, 960, 2,197, 471 and 1,294 hours of new flights.

## What it cannot do

- **Carburetor ice comes late**, and only in half to two thirds of the cases. It needs 7 to 9 minutes, and RPM is then down by 11 to 15%. Ice that costs less than 0.7% of RPM a minute is never told: 17 RPM at 2,400, or 36 at the 5,000 of a Rotax. A pilot who eases the throttle back in small steps looks just like it, and every faster rule that was tried gave false warnings.
- **Fuel that runs out** gives about 12 seconds of warning. That is too short for it.
- **A magneto that dies quietly**, a short cough, a weak but steady cylinder, one of two carburetors: mostly missed. So is, in seven of ten cases, **a valve that sticks** and costs much more RPM than a cylinder that only stops firing.
- **A cylinder that fades** over a quarter of an hour or longer, and **two cylinders that stop at once**: mostly missed. The pilot feels the second one.
- **A constant-speed prop hides** ice, any other slow loss of power, and a cylinder that is out now and then for a while: RPM stays. Only one that cuts out every few seconds makes it swing. How far is a guess: no real governor was measured.
- **A governor that hunts** is told only when RPM swings by more than a fortieth from top to bottom, 60 RPM at 2,400. Each reading takes two seconds, so a fast swing looks smaller than it is. The propeller of the simulation swings by 32 RPM up and 32 down every 3.4 seconds. That is told on a Rotax, whose propeller turns slowly, and on no other engine.
- **Cut-outs of a second or less** are never told, and on sixes and radials with a fixed-pitch prop longer ones are often missed too: each costs too little RPM.
- **At an RPM that is new in the flight**, or after the device was moved, there is little to compare with.
- **Half an hour of noise that covers the tones**, rain for example: a cylinder that stops in it can be normal to it afterward.
- **A loud harmless sound** hides a cylinder that stops later at the same RPM, once it was told or learned: that cylinder is told only when both together are clearly louder.
- **A steady hum right beside the beat**, as loud as its clearest tone and less than about 1.5 Hz from it, such as a fan next to the device: the two swell and fade together, and that looks like uneven running. Its warning is false. Several ways to tell the two apart were tried, and with each of them more real misfires would have been missed.
- **Bursts of power** of half a minute or longer while the airplane loiters with the throttle back: each of them ends what was learned there, and a cylinder that stops in between is often not told. The same goes for power that comes back in two steps with minutes between them.
- **Ten minutes or more with much less power at the same RPM**, level and with a constant-speed prop. 35% of power instead of 75% is enough, although the engine is then only 3 to 4 dB quieter. A cylinder that stops in the first 6 to 8 minutes after the old power is back is told about half as often as otherwise, and after 40 minutes at low power only about a quarter as often.
- **Far outside the usual RPM** it reads a wrong one: twice too much below half of the redline, and half from 5% above it.
- A fault that begins at takeoff or in the first five minutes or so is mostly normal to it.

## What only real flights can show

- Whether healthy engines stay quiet. To claim one false warning in 1,000 hours, nearly 3,000 hours without a single one are needed.
- Whether the cabin, the microphone and iOS behave as assumed: the level of the low tones (a phone case or a "voice" mode cuts them), clicks in a headset, sounds of other apps, battery and heat.
- How often pilots do things that the simulation does not have.

Test builds keep a log of each flight: the numbers of every look, no sound and no position (`EngineFlightLog`). [`../Tools/engine_replay`](../Tools/engine_replay/README.md) gives them to the code of a checkout again. Before any limit changes, all logs of healthy flights have to stay quiet.

## For a change

- [`../Tools/engine_sim`](../Tools/engine_sim/README.md) flies the simulated flights through the app's own code.
- Change a limit only with a new check on flights that were not used to find it. Every rule here looked better on the flights it was tuned on: the first version of these questions seemed to give no false warning and gave one in 71 hours on new flights.
- Count false warnings by flights, not by notices, and show how many hours are behind a number.
- `Powerplant/` follows NASA's Power of Ten; `Tools/check_power_of_ten.py` checks it. Constants of the signal processing have a twin in `python-legacy/powerplant/detector.py`.
