# Simulated flights for the engine listener

In flight, the app listens to the engine and says when it sounds different from earlier in the same flight ([ENGINE_IN_FLIGHT.md](../../docs/ENGINE_IN_FLIGHT.md)). This tool shows how often it does so for no reason, and what it finds. It flies simulated airplanes from takeoff to landing, with and without faults, makes the sound of each flight, and gives it to the app's own classes from this checkout (`EngineFlightWatch` and everything below it).

```bash
bash ios/Tools/engine_sim/sim.sh --flights 400 --first 900000               # healthy engines: every notice is a false one
bash ios/Tools/engine_sim/sim.sh --flights 448 --first 900000 --faults all  # 28 flights with each of the 16 faults
```

The first run after a change of the code compiles it, which takes about half a minute. An hour of flight takes about 4 seconds of one core of an M1 Max.

Nobody should change a limit of the watch without it: see [To check a change](#to-check-a-change).

## What it cannot show

It is only a simulation. There is no real engine, no real microphone and no real cabin in it. (The unit tests have a smaller simulation of their own, `EngineSim.swift`.)

- How loud things are, how different the cylinders of a healthy engine are, what pilots do and how often, and how a fault begins: nearly all of this is estimated. Where a number was measured, the code says where it comes from.
- So it can show that a rule is bad. That a rule is good, only real flights can show.
- It gives sound to the watch the way the app does, but the rest of the app is missing. The app also closes the microphone for some seconds when it gives a notice, and it does not listen during live transcription, on a low battery or on a hot device.
- Twins and two-strokes are not in it, because the app does not watch them in flight.

Where the simulation is simpler than an airplane, so that a result can be too good or too bad:

- The governor of a constant-speed prop makes up for a cylinder that stops in about 0.7 seconds. That is a slow one: makers allow 0.5 to 1.5 seconds for a whole change of RPM. With a quick one RPM swings less, and then `cut-outs` are not found with such a prop.
- With a constant-speed prop a fault costs no airspeed, except `one-carb-ices` and `coughs`, and `throttle-creep` only lowers RPM.
- Faults happen only on flights from one airport to another, never in training or in the pattern.
- Diesels are leaned like gasoline engines, and the UL520 can get carburetor ice although it has fuel injection.
- All noise comes from three loops of two minutes that the program makes, and all speech from 24 made-up voices.
- In every third flight the app does not know the height above the ground, except with `wrong-height`.

## Options

| Option | What it does |
| --- | --- |
| `--flights 100` | So many flights |
| `--first 900000` | The number of the first flight. Everything in a flight follows from its number, so the same number is the same flight again. With several faults, the fault and the airplane follow from the place in the run: then only runs with the same `--first` and `--faults` can be compared. On another kind of processor the last digits can differ, and with them, rarely, a result |
| `--faults A,B` | What goes wrong, in turn. `all`: each of the faults. Without it nothing goes wrong |
| `--fleet new` | The 14 airplanes that no limit was ever tuned on, instead of the 28 known ones. `known+new`: all of them |
| `--airplanes "A, B"` | Only these airplanes, in turn. With several faults, every fault gets its turn before the next airplane comes. So `--faults all` needs 448 flights to reach each airplane with each fault, and 224 with the new fleet |
| `--scene A+B` | Odd ways of flying, all of them in each flight |
| `--strength 1` | How far the scenes go. 1.5: half as much again. About half of the scenes have no strength, and `--help` names them |
| `--odd A+B` | Odd sounds, all of them in each flight |
| `--wrong A+B` | What the pilot entered wrong |
| `--lop 0.4` | The share of the leanings that end lean of peak, on engines with fuel injection |
| `--no-motion-sensor` | The app does not notice that the device is moved |
| `--looks` | Prints every look at the sound, and what happened in the flight. Only with `--flights 1` |
| `--jobs 8` | So many flights at a time. Without it: two fewer than the Mac has cores |
| `--lines FOLDER` | Keeps the lines of the flights there. Without it they go to a temporary folder |
| `--help` | All options and names |

A scene or a wrong detail that would change nothing on an airplane, or in a flight that stays in the pattern, is not flown with it. The summary says how many flights that were.

## Airplanes

The limits of the watch were found with these:

| | Fixed pitch | Constant speed |
| --- | --- | --- |
| Four cylinders | A-65 Cub, O-200 C150, O-235 C152, O-320 C172, O-360 PA-28, Jabiru 2200 | IO-360 2-blade, IO-360 3-blade, IO-360 crossover, AE300 diesel, SMA diesel |
| Six or eight cylinders | O-300 C172, Jabiru 3300 | O-470 C182, IO-540, IO-550, TSIO-360, TSIO-550, GTSIO-520, IO-720 |
| Rotax | Rotax 912, Rotax 912 2-blade | Rotax 914 |
| Radial | Kinner, W-670 | R-985, M-14P 2-blade, M-14P 3-blade |

And no limit was ever tuned on these. `--fleet new` flies them, to show whether the rules also fit engines that nobody had in mind:

| | Fixed pitch | Constant speed |
| --- | --- | --- |
| Four cylinders | C-85 C120, Gipsy Major, AeroVee | IO-390, IO-360 4-blade |
| Six cylinders | Franklin, GO-300 C175, Ranger, UL520 | O-540 Dakota, GO-480 Helio, TIO-540 T206 |
| Rotax | | Rotax 915 |
| Radial | | R-1340 T-6 |

No two of a kind are the same: each flight has its own differences between the cylinders, its own cabin, and its own place for the device.

Of the flights without a fault, half go from one airport to another, 3 in 10 are training, and 2 in 10 stay in the pattern. In all of them things happen that must not lead to a notice: leaning, carburetor heat, other power settings and altitudes, gusts, thermals, rain, an open window, voices, hums, a device that is moved or picked up. In some the pilot checks the mags in cruise or leans until the engine runs rough, or a healthy engine coughs.

## Faults

They begin in the cruise, after its first four minutes, and in one flight of six at any time from the sixth minute on. What begins before that is not in the numbers: it is part of the usual sound. All of these flights go from one airport to another, with 14 minutes of cruise, or 26 when a fault needs time to show. So what the summary calls "ever" is before that landing.

| Fault | What happens |
| --- | --- |
| `dead-cylinder` | One cylinder does nothing, or next to nothing |
| `weak-cylinder` | One cylinder does about half of its work |
| `intermittent-cylinder` | One cylinder comes and goes, and it is gone more and more |
| `sticky-valve` | A valve sticks and comes free again: one cylinder is out for 5 seconds to 10 minutes, once to three times, and then works as before |
| `fouled-plug` | One plug fires only now and then, and clears after 3 to 10 minutes |
| `misfires` | 6 to 20% of the firings fail, in any cylinder |
| `coughs` | Everything misses for about a second, 20 to 120 times an hour |
| `one-carb-ices` | Rotax: one of the two carburetors ices up, and every other cylinder gets weak |
| `carb-ice` | Fixed pitch: RPM falls by 6 to 45 a minute, then the engine runs rough and stops |
| `throttle-creep` | Fixed pitch: the throttle creeps back, by 6 to 40 RPM a minute |
| `fuel-runs-out` | RPM surges, and after 25 seconds the engine stops |
| `dead-mag` | Fixed pitch: one mag dies quietly |
| `governor-hunts` | Constant speed: RPM swings back and forth |
| `hard-misfires` | 20 to 50% of the firings fail, in any cylinder, as with a stripped distributor gear or a lot of water in the fuel |
| `stuck-valve` | Fixed pitch: a valve sticks for good, and not for a while as with `sticky-valve`. Its cylinder does nothing, or next to nothing, and costs 1.3 to 2.6 times as much RPM as its missing work alone |
| `cut-outs` | One cylinder is out for 1.5 to 6 seconds again and again, with 2 to 8 seconds between. RPM never settles |

## Scenes

Things that the ordinary flights do not have. Nothing is wrong with the engine in them, unless there is a fault as well.

| Scene | What happens |
| --- | --- |
| `power-settings` | Constant speed: a new RPM and a new manifold pressure every few minutes |
| `manifold-pressure` | Constant speed: the same RPM, and another manifold pressure every few minutes |
| `restless-governor` | Constant speed: the governor hunts a little for some minutes, again and again |
| `throttle-steps` | Fixed pitch: the throttle goes back in three to six small steps, and up again after some minutes. With `--wrong pitch` it is the RPM lever of a constant-speed prop |
| `descent-steps` | Fixed pitch: the same in a slow descent |
| `slow-climb` | Fixed pitch: a slow climb with the throttle where it is |
| `loiter` | Fixed pitch: slower for some minutes, with flaps and with the throttle where it is |
| `slow-leaning` | Fixed pitch: leaned slowly until RPM falls, and left there |
| `porpoising` | Fixed pitch: the autopilot hunts for its altitude, and the speed swings |
| `mountain-wave` | Fixed pitch: the speed comes and goes with long up and down drafts |
| `carb-heat` | Carburetor heat for 3 to 10 minutes |
| `uneven-carb-heat` | The same, and every cylinder gets another share of the fuel with it |
| `mixture-changes` | Rich, best power, lean of peak and back |
| `mag-checks` | A mag check in cruise every 10 to 20 minutes |
| `tank-runs-dry` | The engine stumbles for some seconds, until the other tank is selected |
| `fuel-pump` | An electric pump goes on and off, and the cowl flaps are moved |
| `fuel-injection` | Fixed pitch: fuel injection instead of a carburetor, as in a Cessna 172S |
| `rough-engine` | It runs rough from the start |
| `gets-smoother` | It runs rough at first, and smooth after some minutes |
| `gets-rougher` | The other way round |
| `prop-imbalance` | The blades are not in balance |
| `long-flight` | The cruise is four to seven times as long |
| `airwork` | An hour of maneuvers: chandelles, lazy eights, spirals, stalls, steep turns, go-arounds |
| `towing` | Full power at little speed for ten minutes, down fast, and again |
| `skydivers` | Twenty minutes up, slow for the jump, and down fast |
| `glides` | Long glides at idle, with the engine cleared now and then |
| `level-at-low-power` | Level with the throttle well back for 3 to 12 minutes, in a hold or while slowing down, or at idle for 1 to 4 minutes, carried by rising air |
| `formation` | The throttle never rests for 5 to 15 minutes |
| `rough-air` | Rough air for a quarter of an hour, and less power for it |
| `strong-wind` | A wind of half to almost all of the airspeed: out against it, and after half of the flight back with it |
| `gps-lost` | GPS gives nothing, no altitude, or no speed for some minutes |
| `gps-jumps` | Its altitude or speed jumps, or the altitude stands still |
| `gps-trouble` | All of that |
| `wrong-height` | The height above the ground is wrong by up to 900 ft |
| `device-moves` | The device is moved every 8 to 12 minutes |
| `other-app` | Another app is in front for 6 to 15 minutes, again and again |
| `late-start` | The app is started in flight |

## Odd sounds

| Sound | What it is |
| --- | --- |
| `fans-and-pumps` | One to three fans, pumps or inverters, which go on and off |
| `accessory` | A vacuum pump, an alternator, a compressor: its tones follow RPM, and its load comes and goes |
| `rattle` | A loose part that is hit by the crank or the prop |
| `music` | Music or a podcast |
| `radio` | A busy radio on a loudspeaker |
| `shower-or-vent` | Heavy rain, or a vent with a hollow note |
| `wind` | Wind on the microphone |
| `taps` | Somebody types on the device or writes on it with a pencil |
| `phone` | A phone that buzzes beside the device |
| `wingman` | Another airplane in formation |
| `open-door` | A door pops open |
| `microphone` | A microphone that changes the sound: automatic gain, a limiter, a low cut, a finger on it |
| `holes` | Short holes in the sound that the app does not notice |

## Wrong details

| Detail | What the pilot entered |
| --- | --- |
| `4-cylinders`, `6-cylinders` | Four instead of six, or six instead of four |
| `2-blades`, `3-blades` | Two instead of three, or three instead of two |
| `no-gear` | Direct drive for an engine with a gearbox |
| `redline-2700` | A redline of 2,700 RPM, whatever it is |
| `green-arc` | 2,500 RPM, the top of the green arc, instead of a redline near 2,700 |
| `prop-redline` | The redline of the prop instead of that of the crank |
| `pitch` | Fixed pitch instead of constant speed, or the other way round |
| `nothing-entered` | Nothing: the app takes its defaults |
| `another-airplane` | The details of another airplane |

## What comes out

An example. Its numbers change with the code:

```
bash ios/Tools/engine_sim/sim.sh --flights 56 --first 700100 --faults dead-cylinder,carb-ice

56 flights, 21.8 hours without a fault.
The microphone was on for 50% of the time. The app looked at the sound 8,628 times. In 97% of these looks it heard an engine, and in 92% of those it had the right RPM.
What it was doing after a look: learning 52%, comparing 26%, suspicious 12%, settling 5%, quiet 3%, restless 1%, unheard 0%.

False notices: none in 22 hours. That shows no more than that there is less than one in 7 hours.

False hints for the list after landing: none in 22 hours. That shows no more than that there is less than one in 7 hours.

What the app noticed               flights  in 3 minutes  ever   after  or in the list
carb-ice                                28            0%   57%   588 s             68%
  Rotax                                  5            0%   40%   588 s             60%
  four cylinders                        12            0%   50%   652 s             58%
  radial                                 6            0%   50%   633 s             67%
  six or eight cylinders                 5            0%  100%   482 s            100%
dead-cylinder                           28           36%   36%    55 s             50%
  Rotax                                  3           33%   33%    65 s             67%
  four cylinders                        11           36%   36%    54 s             45%
  radial                                 5            0%    0%       -              0%
  six or eight cylinders                 9           56%   56%    59 s             78%

Not noticed, one example for each fault:
    --flights 1 --first 700103 --faults carb-ice --airplanes "Kinner"
    --flights 1 --first 700104 --faults dead-cylinder --airplanes "Kinner"

With the options below a flight, sim.sh flies it again. --looks prints everything that the app measured in it.
The lines of these flights: /var/folders/.../obelisk-engine-sim/lines/2026-12-31_23.48.49_88481.jsonl
```

- **Hours without a fault** are all hours of the healthy flights, and the time before the fault in the others.
- **Right RPM**: within 1.5% of the engine's RPM at the end of the look. RPM can change within a look, so a few that count as wrong are right.
- **What it was doing after a look**: the app's `Stage`. `learning` means that it does not know this RPM well enough yet, and cannot compare. `quiet` means that the engine is much quieter than before, as with the throttle back, and `restless` that RPM moves too much. That is not compared either.
- **False notices** interrupt the pilot for nothing, and **false hints** go to the list after landing for nothing. Both are counted by flights, because one reason often leads to several. A notice before the fault is a false one as well.
- **In 3 minutes, ever**: the share of the flights with a notice after the fault began. **After** is the median time, among the flights with a notice. **Or in the list**: a notice or a hint.

To see one flight again, give `sim.sh` the options that stand below it, and add `--looks`:

```
bash ios/Tools/engine_sim/sim.sh --flights 1 --first 700001 --faults dead-cylinder --airplanes "O-360 PA-28" --looks

time   phase     RPM    true   spread  jumps  between  murk   app         what goes on
...
1445   cruise    2438   2429   0.17    0.4    -12.9    0.00   comparing
1477   cruise    2423   2425   0.07    0.2    -10.4    0.01   comparing
1509   cruise    2129   2161   1.37    0.5    -4.2     0.02   suspicious  FAULT
1517   cruise    2168   2166   0.13    0.2    -2.3     0.01   learning    FAULT
1525   cruise    2172   2163   0.09    0.4    -5.4     0.03   learning    FAULT
...
1549   cruise    2172   2167   0.07    0.4    -1.3     0.01   learning    FAULT
1557   cruise    2176   2187   0.15    0.4    -1.0     0.01   learning    FAULT, NOTICE roughSinceDrop
...
```

`between` is how loud it is between the beats, in dB (0: as when one cylinder has stopped), and `murk` is how much of that is noise. `jumps` is how much RPM jumps from one quarter second to the next, in thousandths, and `spread` how far it moves within the look, in percent. [EngineLook](../../ATCTranscribe/Powerplant/EngineLook.swift) explains them.

### The lines

Each flight is a line of JSON in a file, and the last line of the output says where. `summary.py` takes one or more of these files and prints the summary again. Times are in seconds since takeoff.

| Field | What it holds |
| --- | --- |
| `flight`, `airplane`, `group`, `mission`, `fault` | Which flight it was |
| `again` | The options that fly only this flight again |
| `notFlown` | Why it was not flown. Most other fields are then missing |
| `began` | When the fault began. Missing: there was none |
| `seconds`, `listened` | How long the flight was, and how long the microphone was on |
| `flightsNoticed` | How often the app thought that a flight began |
| `looks` | How many looks there were, by what the app was doing after each of them |
| `heard`, `rightRPM` | In how many of them the app heard an engine, and in how many with the right RPM |
| `notices` | Each with its time `at`, its `kind`, whether it is a notice or a hint (`isSure`), `rpm` now (on average over the last looks; in the last look when RPM slips; the lowest when it drops and comes back, or swings), the `usualRPM`, the size of the change in `cylinders`, and the `phase` of the flight. What this kind of notice does not measure is missing |

## To check a change

Every rule looks good on the flights that it was made for. The first version of the watch seemed to give no false notice, and gave one in 71 hours on new flights.

1. Fly the same numbers with the old code and with the new code, each with its own `--lines` folder, and compare. Use as many as you like to find the best limit. These numbers are then used up.
2. Then fly numbers that nobody has used. Only these flights count. When you change something after that, they are used up as well, and it takes new ones.
3. Fly healthy engines for the false notices, and `--faults all` for what is found. Then the scenes, the odd sounds and the wrong details: a rule can be quiet in ordinary flights and not in these. At the end, fly all of it with `--fleet new`. Whoever changes a rule because of what these engines show has tuned on them, and needs others.
4. Count false notices by flights, not by notices, and always say in how many hours. Without a single one in 3,000 hours (about 2,800 healthy flights) there is less than one in 1,000 hours. Fewer hours do not show that, and with one notice it takes 4,700.
5. Write down here which numbers you used.

Used up: all below 2700000. Without `--first` the tool flies from 900000 on, so that is only for trying it.
