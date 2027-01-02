"""NASA/JPL "Power of Ten" checks for the engine-sound listener (ios/ATCTranscribe/Powerplant/).

    python3 ios/Tools/check_power_of_ten.py            # exits 1 on any violation

SwiftLint is not installed in this project and Xcode cannot apply warnings-as-errors to one folder
of a Swift target, so the mechanical rules are checked here instead:

  rule 1  no direct recursion (a function calling itself by name, with or without `self.`)
  rule 3  no allocating calls (.append / .insert / .map / .compactMap / .flatMap / .filter / .sorted /
          .reduce / .joined / .split / .reserveCapacity / .replaceSubrange / Array( / Set( / Dictionary( / String( / Data( /
          [Type](something) / string interpolation, except in a check's message) unless the line carries
          `// p10: alloc-ok <why>`. [Type](repeating: ...) may stand in an init and as the value of a property: that is
          where the buffers are made
  rule 4  function bodies <= 60 lines
  rule 5  reported: checks (assert / precondition / guard) per function; average must be >= 2 over
          functions longer than 5 lines
  rule 8  no conditional compilation (#if) in this folder; the feature gate lives in Core/Features
  rule 9  no @escaping closures, no pointer-to-pointer types, no unowned(unsafe)
  rule 10 no try! / as! (crash-on-failure shortcuts)

Rules 2, 6 and 7 (loop bounds, scope, checked returns) need a reader; they are reviewed by hand and
documented in each file's header.
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent / "ATCTranscribe" / "Powerplant"
MAX_BODY = 60
FUNC_RE = re.compile(r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:[a-z]+(?:\(\w+\))?\s+)*(func\s+(\w+)|init\??)\s*[(<]")
ALLOC_RE = re.compile(r"\.(?:compactMap|flatMap|map|filter|sorted)\s*[{(]|\.(?:append|insert|reduce|joined|split|reserveCapacity|replaceSubrange)\("
                      r"|\b(?:Array|ContiguousArray|Set|Dictionary|String|Data)(?:<[^>()]*>)?\((?!\))"
                      r"|\[+[A-Z][\w.: \[\]?]*\]\((?!\)|repeating:)")
FILL_RE = re.compile(r"\]\(repeating:")
TEXT_RE = re.compile(r"\\\(")          # "\(value)": builds a String
MESSAGE_RE = re.compile(r"\b(assert|precondition)\b")
CHECK_RE = re.compile(r"\b(assert|precondition|guard)\b")
BANNED = [(re.compile(r"^\s*#if\b"), "rule 8: #if"), (re.compile(r"@escaping"), "rule 9: @escaping"),
          (re.compile(r"Unsafe\w*Pointer<\s*Unsafe"), "rule 9: pointer to pointer"),
          (re.compile(r"unowned\(unsafe\)"), "rule 9: unowned(unsafe)"),
          (re.compile(r"\btry!"), "rule 10: try!"), (re.compile(r"\bas!"), "rule 10: as!")]


def strip_comment(line: str) -> str:
    return line.split("//", 1)[0]


def functions(lines):
    """Yield (name, start_index, end_index) for each func/init, by brace matching.

    A protocol requirement has no body: its declaration ends, parentheses closed, with no "{".
    """
    i = 0
    while i < len(lines):
        m = FUNC_RE.match(strip_comment(lines[i]))
        if not m:
            i += 1
            continue
        depth, parens, started, j = 0, 0, False, i
        while j < len(lines):
            code = strip_comment(lines[j])
            depth += code.count("{") - code.count("}")
            parens += code.count("(") - code.count(")")
            started = started or "{" in code
            if started and depth <= 0:
                yield (m.group(2) or "init"), i, j
                break
            following = strip_comment(lines[j + 1]).strip() if j + 1 < len(lines) else ""
            if not started and parens <= 0 and not following.startswith(("{", "->", "where", "throws", "async")):
                break
            j += 1
        i += 1


def check_file(path: pathlib.Path, errors: list, stats: list):
    lines = path.read_text().splitlines()
    for n, line in enumerate(lines, 1):
        for rx, why in BANNED:
            if rx.search(strip_comment(line)):
                errors.append(f"{path.name}:{n}: {why}")
        code = strip_comment(line)
        if (ALLOC_RE.search(code) or (TEXT_RE.search(code) and not MESSAGE_RE.search(code))) and "p10: alloc-ok" not in line:
            errors.append(f"{path.name}:{n}: rule 3: allocating call (mark `// p10: alloc-ok <why>` if off the hot path)")
    for name, a, b in functions(lines):
        for n in range(a, b + 1) if name != "init" else ():
            if FILL_RE.search(strip_comment(lines[n])) and "p10: alloc-ok" not in lines[n]:
                errors.append(f"{path.name}:{n + 1}: rule 3: {name} makes an array each time it is called")
        body = b - a - 1
        if body > MAX_BODY:
            errors.append(f"{path.name}:{a + 1}: rule 4: {name} body is {body} lines (> {MAX_BODY})")
        # A one-line function has its body on the line of its name, after the first "{".
        code = [strip_comment(x) for x in lines[a + 1:b]] or [strip_comment(lines[a]).split("{", 1)[-1]]
        if name != "init" and any(re.search(rf"(?:(?<![.\w])|\bself\.){name}\(", c) for c in code):
            errors.append(f"{path.name}:{a + 1}: rule 1: {name} appears to call itself")
        if body > 5:
            stats.append((path.name, name, sum(len(CHECK_RE.findall(c)) for c in code)))


def main() -> int:
    errors, stats = [], []
    files = sorted(ROOT.glob("*.swift"))
    if not files:
        print(f"no Swift files under {ROOT}")
        return 1
    for f in files:
        check_file(f, errors, stats)
    avg = sum(s[2] for s in stats) / max(len(stats), 1)
    print(f"{len(files)} files, {len(stats)} functions over 5 lines, {avg:.2f} checks/function (rule 5 needs >= 2)")
    for fname, name, n in stats:
        if n == 0:
            print(f"  note: {fname}: {name} has no assert/precondition/guard")
    if avg < 2:
        errors.append(f"rule 5: average {avg:.2f} checks per function is below 2")
    for e in errors:
        print("VIOLATION", e)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
