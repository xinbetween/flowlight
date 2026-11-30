#!/usr/bin/env python3
"""Canonicalize XcodeGen's equivalent duplicate copy-phase ordering."""

from pathlib import Path
import re
import sys

PROJECT = Path(__file__).resolve().parents[1] / "Flowlight.xcodeproj/project.pbxproj"
PHASE = re.compile(
    r"(?P<header>\t\t(?P<id>[A-F0-9]{24}) /\* Embed Dependencies \*/ = \{\n)"
    r"(?P<body>\t\t\tisa = PBXCopyFilesBuildPhase;\n.*?"
    r'\t\t\tname = "Embed Dependencies";\n'
    r"\t\t\trunOnlyForDeploymentPostprocessing = 0;\n)"
    r"(?P<footer>\t\t\};)",
    re.DOTALL,
)


def main() -> int:
    source = PROJECT.read_text()
    matches = list(PHASE.finditer(source))
    if len(matches) != 2:
        print(
            f"expected exactly two Embed Dependencies phases, found {len(matches)}",
            file=sys.stderr,
        )
        return 1

    direct_target = re.search(
        r"/\* Flowlight \*/ = \{\n\t\t\tisa = PBXNativeTarget;.*?"
        r"\t\t\tbuildPhases = \(\n(?P<phases>.*?)\t\t\t\);",
        source,
        re.DOTALL,
    )
    if direct_target is None:
        print("missing Flowlight target", file=sys.stderr)
        return 1
    if any(f"{match.group('id')} /* Embed Dependencies */" not in direct_target.group("phases")
           for match in matches):
        print("expected both Embed Dependencies phases on the Flowlight target", file=sys.stderr)
        return 1
    bodies = [match.group("body") for match in matches]
    destinations = []
    for body in bodies:
        destination = re.search(r"^\t\t\tdstPath = (.*);$", body, re.MULTILINE)
        if destination is None:
            print("missing Embed Dependencies destination", file=sys.stderr)
            return 1
        destinations.append(destination.group(1))
    if set(destinations) != {"../Library/Helpers", "../Library/SystemExtensions"}:
        print(f"unexpected Flowlight destinations: {destinations}", file=sys.stderr)
        return 1

    ordered_bodies = [body for _, body in sorted(zip(destinations, bodies))]
    pieces = []
    cursor = 0
    for match, body in zip(matches, ordered_bodies):
        pieces.append(source[cursor:match.start()])
        pieces.append(match.group("header") + body + match.group("footer"))
        cursor = match.end()
    pieces.append(source[cursor:])
    PROJECT.write_text("".join(pieces))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
