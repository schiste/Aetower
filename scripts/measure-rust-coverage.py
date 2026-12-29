#!/usr/bin/env python3
"""Measure instrumented workspace source lines with the pinned Rust LLVM."""
from collections import defaultdict
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
RUST = ROOT / "rust"


def test_executable(event):
    if (event.get("reason") == "compiler-artifact" and event.get("executable")
            and event["profile"]["test"]):
        return Path(event["executable"])
    return None


def summarize(files):
    totals = defaultdict(lambda: (0, 0))
    seen = set()
    for entry in files:
        path = Path(entry["filename"])
        if not path.is_relative_to(RUST / "crates") or path.suffix != ".rs":
            continue
        parts = path.relative_to(RUST / "crates").parts
        if (len(parts) < 3 or parts[1] != "src" or "tests" in parts
                or path.name == "tests.rs" or path.name.endswith("_tests.rs")):
            continue
        covered, lines = totals[parts[0]]
        measured = entry["summary"]["lines"]
        hits, count = measured["covered"], measured["count"]
        if path in seen or type(count) is not int or type(hits) is not int or not 0 <= hits <= count:
            raise ValueError(f"duplicate or invalid coverage record for {path}")
        seen.add(path)
        totals[parts[0]] = covered + hits, lines + count
    if not any(lines for _, lines in totals.values()):
        raise ValueError("no instrumented workspace source lines")
    return dict(totals)


def show(totals):
    rows = ["## Rust line coverage", "",
            "Instrumented workspace src files, excluding dedicated test files but including inline tests.", "",
            "| Crate | Covered | Measured | Percent |", "| --- | ---: | ---: | ---: |"]
    overall = (sum(pair[0] for pair in totals.values()), sum(pair[1] for pair in totals.values()))
    for name, (covered, count) in [*sorted(totals.items()), ("Total", overall)]:
        percentage = f"{100 * covered / count:.2f}%" if count else "n/a"
        rows.append(f"| {name} | {covered} | {count} | {percentage} |")
    report = "\n".join(rows) + "\n"
    print(report)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a") as summary:
            summary.write(report)


def compile_tests(build_env, selection):
    command = [os.environ.get("CARGO_BIN", "cargo"), "test", "--locked", "--no-run",
               "--message-format=json-render-diagnostics", *selection]
    result = subprocess.run(command, cwd=RUST, env=build_env, stdout=subprocess.PIPE,
                            text=True, check=True)
    executables = [test_executable(json.loads(line)) for line in result.stdout.splitlines()]
    targets = sorted({path for path in executables if path})
    if not targets:
        raise ValueError("Cargo produced no test executables")
    return targets


def measure(scratch, tools):
    profiles = scratch / "profiles"
    profiles.mkdir()
    build_env = {
        **os.environ, "CARGO_PROFILE_TEST_DEBUG": "0", "CARGO_INCREMENTAL": "0",
        "CARGO_TARGET_DIR": str(RUST / "target/coverage"),
        "RUSTFLAGS": "-C instrument-coverage",
        # Keep build script and proc macro profiles out of test measurements.
        "LLVM_PROFILE_FILE": str(scratch / "compiler-%m.profraw"),
    }
    objects = []
    # Match the ordinary runner's separate feature resolutions. Execute test
    # binaries serially in private directories so no developer state is read.
    generator = "uniffi-bindgen-swift"
    for selection in (["--workspace", "--exclude", generator], ["-p", generator]):
        for binary in compile_tests(build_env, selection):
            with tempfile.TemporaryDirectory(dir=scratch) as home:
                env = {**os.environ, "HOME": home, "XDG_CACHE_HOME": home + "/.cache",
                       "XDG_CONFIG_HOME": home + "/.config", "XDG_DATA_HOME": home + "/.local/share",
                       "LLVM_PROFILE_FILE": str(profiles / "%m-%p.profraw")}
                subprocess.run([binary, "--test-threads=1"], cwd=home, env=env, check=True)
            objects.extend(["-object", str(binary)])
    merged = scratch / "tests.profdata"
    subprocess.run([tools / "llvm-profdata", "merge", "-sparse", profiles, "-o", merged], check=True)
    export = subprocess.check_output(
        [tools / "llvm-cov", "export", "--summary-only", f"-instr-profile={merged}", *objects]
    )
    files = [entry for data in json.loads(export)["data"] for entry in data["files"]]
    show(summarize(files))


def main():
    libdir = subprocess.check_output(["rustc", "--print", "target-libdir"], text=True, cwd=RUST)
    tools = Path(libdir.strip()).parent / "bin"
    if not all((tools / name).is_file() for name in ("llvm-cov", "llvm-profdata")):
        sys.exit("Install the matching tools with rustup component add llvm-tools-preview")
    with tempfile.TemporaryDirectory(prefix="aetower-coverage-") as directory:
        measure(Path(directory).resolve(), tools)


if __name__ == "__main__":
    main()
