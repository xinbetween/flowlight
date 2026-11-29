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
    if len(matches) != 3:
        print(
            f"expected exactly three Embed Dependencies phases, found {len(matches)}",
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
    # The Store target has its own SystemExtensions copy phase. Canonicalize only the Developer target's pair.
    matches = [match for match in matches if
               f"{match.group('id')} /* Embed Dependencies */" in direct_target.group("phases")]
    if len(matches) != 2:
        print("expected two Developer Embed Dependencies phases", file=sys.stderr)
        return 1
    bodies = [match.group("body") for match in matches]
    destinations = [re.search(r"^\t\t\tdstPath = (.*);$", body, re.MULTILINE).group(1) for body in bodies]
    if set(destinations) != {"../Library/Helpers", "../Library/SystemExtensions"}:
        print(f"unexpected Developer destinations: {destinations}", file=sys.stderr)
        return 1

    ordered_bodies = sorted(bodies, key=lambda body: re.search(
        r"^\t\t\tdstPath = (.*);$", body, re.MULTILINE
    ).group(1))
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
