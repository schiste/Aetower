"""Summarize instrumented application source lines from a SwiftPM LLVM export."""
import json
import os
from pathlib import Path
import sys


SOURCES = (Path(__file__).resolve().parents[1] / "macos/Sources").resolve()
TARGETS = ("AetowerUI", "AetowerBridge", "AetowerApp")


def line_counts(export):
    if export["type"] != "llvm.coverage.json.export":
        raise ValueError("expected an LLVM JSON export")
    # Each tuple records files, executed lines and instrumented lines.
    counts = {target: (0, 0, 0) for target in TARGETS}
    seen = set()
    for data in export["data"]:
        for record in data["files"]:
            path = Path(record["filename"]).resolve()
            if path.suffix != ".swift" or not path.is_relative_to(SOURCES):
                continue
            target = path.relative_to(SOURCES).parts[0]
            if target not in counts:
                continue
            if path in seen:
                raise ValueError(f"duplicate file in export: {path}")
            seen.add(path)
            lines = record["summary"]["lines"]
            hit, total = lines["covered"], lines["count"]
            if type(hit) is not int or type(total) is not int or not 0 <= hit <= total:
                raise ValueError(f"invalid line counts for {path}")
            if total:
                files, executed, instrumented = counts[target]
                counts[target] = (files + 1, executed + hit, instrumented + total)
    counts["Total"] = tuple(map(sum, zip(*counts.values())))
    if not counts["Total"][2]:
        raise ValueError("no instrumented lines in the selected Swift targets")
    return counts


def summary(counts):
    rows = [
        "### Swift line coverage",
        "",
        "Only instrumented Swift files in the listed targets count toward the total. "
        "A dash indicates no instrumented lines for that target.",
        "",
        "| Target | Files | Executed lines | Instrumented lines | Coverage |",
        "| --- | ---: | ---: | ---: | ---: |",
    ]
    for name, (files, hit, total) in counts.items():
        metrics = f"{hit} | {total} | {hit / total:.1%}" if total else "— | — | —"
        rows.append(f"| {name} | {files} | {metrics} |")
    return "\n".join(rows) + "\n"


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: report-swift-coverage.py SWIFTPM_EXPORT.json")
    try:
        with Path(sys.argv[1]).open(encoding="utf-8") as source:
            report = summary(line_counts(json.load(source)))
        if destination := os.environ.get("GITHUB_STEP_SUMMARY"):
            with Path(destination).open("a", encoding="utf-8") as output:
                output.write(report)
        print(report, end="")
    except (OSError, KeyError, TypeError, ValueError) as error:
        raise SystemExit(f"Swift coverage unavailable: {error}") from error
