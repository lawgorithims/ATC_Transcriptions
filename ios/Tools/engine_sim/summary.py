#!/usr/bin/env python3
"""Says what the engine listener made of simulated flights. sim.sh calls it with the lines of its flights.

    python3 ios/Tools/engine_sim/summary.py <file of lines> ...

Several files count as one run, and a flight that is in two of them counts once.
"""
import json
import sys
from collections import Counter, defaultdict

WHAT = {
    "uneven": "RPM jumps from one quarter second to the next",
    "changed": "the tones between the beats changed",
    "louder": "louder between the beats than before at this RPM",
    "roughSinceDrop": "RPM fell, and since then it is louder between the beats",
    "rpmSlides": "RPM slides down",
    "loudest": "louder between the beats than ever before",
    "rpmDips": "RPM drops and comes back, again and again",
    "rpmSwings": "RPM swings, although a governor should hold it",
}
# A look at the sound takes 8 seconds. One that began up to 4 seconds before the fault has more of it than not.
EARLY = 4
SOON = 180


def share(part, whole):
    return f"{100 * part / max(whole, 1):.0f}%"


def clock(seconds):
    return f"{seconds // 3600:.0f}:{seconds // 60 % 60:02.0f}:{seconds % 60:02.0f}"


def read(paths):
    lines = {}
    for path in paths:
        with open(path) as file:
            new = [json.loads(line) for line in file]
        numbers = {line["flight"] for line in new}
        missing = sorted(set(range(min(numbers), max(numbers))) - numbers) if numbers else []
        if missing:
            print(f"{path}: {len(missing)} flights are missing, number {missing[0]} first. A process stopped there.\n")
        lines.update({line["again"]: line for line in new})
    return sorted(lines.values(), key=lambda line: line["flight"])


def healthy_hours(flights):
    """Until the fault begins. When the flight was over before, the engine was healthy."""
    return sum(f.get("began", f["seconds"]) for f in flights) / 3600


def show_listening(flights):
    stages = Counter()
    for f in flights:
        stages.update(f["looks"])
    looks, heard, right = sum(stages.values()), sum(f["heard"] for f in flights), sum(f["rightRPM"] for f in flights)
    listened = share(sum(f["listened"] for f in flights), sum(f["seconds"] for f in flights))
    print(f"The microphone was on for {listened} of the time. The app looked at the sound {looks:,} times. In {share(heard, looks)} of these looks "
          f"it heard an engine, and in {share(right, heard)} of those it had the right RPM.")
    print("What it was doing after a look: " + ", ".join(f"{stage} {share(n, looks)}" for stage, n in stages.most_common()) + ".")
    odd = sum(f["flightsNoticed"] != 1 for f in flights)
    if odd:
        print(f"In {odd} of the flights it noticed no takeoff, or more than one.")


def show_false(flights, hours, is_sure, name):
    """By flights, because one reason often gives several."""
    def is_false(f, n):
        return n["isSure"] == is_sure and ("began" not in f or n["at"] < f["began"] - EARLY)

    found = [(f, [n for n in f["notices"] if is_false(f, n)]) for f in flights]
    found = [(f, notices) for f, notices in found if notices]
    if not found:
        print(f"\nFalse {name}: none in {hours:,.0f} hours. That shows no more than that there is less than one in {hours / 3:,.0f} hours.")
        return
    count = sum(len(notices) for _, notices in found)
    print(f"\nFalse {name}: {count}, in {len(found)} of the flights. That is one such flight in {hours / len(found):,.0f} hours.")
    for f, notices in found:
        for n in notices:
            rpm = [f"{word} {n[key]:,.0f} RPM" for word, key in (("at", "rpm"), ("usually", "usualRPM")) if key in n]
            print(f"  {f['airplane']}, {clock(n['at'])}, {n['phase']}: {WHAT.get(n['kind'], n['kind'])}" + (f" ({', '.join(rpm)})" if rpm else ""))
        print(f"    {f['again']}")


def show_found(flights):
    rows, missed = defaultdict(list), {}
    for f in flights:
        later = [n for n in f["notices"] if n["at"] >= f["began"] - EARLY]
        after = next((max(0, n["at"] - f["began"]) for n in later if n["isSure"]), None)
        for group in ("", f["group"]):
            rows[f["fault"], group].append((after, bool(later)))
        if after is None:
            missed.setdefault(f["fault"], f["again"])
    print(f"\n{'What the app noticed':34}{'flights':>8}{'in 3 minutes':>14}{'ever':>6}{'after':>8}{'or in the list':>16}")
    for (fault, group), row in sorted(rows.items()):
        times = sorted(after for after, _ in row if after is not None)
        median = f"{times[len(times) // 2]:.0f} s" if times else "-"
        soon, listed = sum(t <= SOON for t in times), sum(listed for _, listed in row)
        print(f"{'  ' + group if group else fault:34}{len(row):8}{share(soon, len(row)):>14}{share(len(times), len(row)):>6}{median:>8}"
              f"{share(listed, len(row)):>16}")
    if missed:
        print("\nNot noticed, one example for each fault:")
        for again in missed.values():
            print(f"    {again}")


def main(paths):
    lines = read(paths)
    flights = [f for f in lines if "notFlown" not in f]
    hours = healthy_hours(flights)
    print(f"{len(flights):,} flights, {hours:,.1f} hours without a fault.")
    for why, number in Counter(f["notFlown"] for f in lines if "notFlown" in f).most_common():
        print(f"{number:,} more were not flown: {why}.")
    if not flights:
        return
    show_listening(flights)
    show_false(flights, hours, True, "notices")
    show_false(flights, hours, False, "hints for the list after landing")
    faulty = [f for f in flights if "began" in f]
    if faulty:
        show_found(faulty)
    if faulty or any(f["notices"] for f in flights):
        print("\nWith the options below a flight, sim.sh flies it again. --looks prints everything that the app measured in it.")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    main(sys.argv[1:])
