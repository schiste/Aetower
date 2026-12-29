#!/usr/bin/env python3
"""Append the locked macOS dependency notices without exposing build paths."""
from collections import defaultdict
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
PINNED = ROOT / "third-party/licenses"


def text(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"missing reviewed text {path.name}")
    contents = path.read_text(encoding="utf-8").strip()
    if not contents:
        raise ValueError(f"empty license {path.name}")
    return contents


def upstream(project, revision):
    if not re.fullmatch(r"[a-f0-9]{40}", revision):
        raise ValueError(f"invalid revision for {project}")
    return text(PINNED / f"{project}-{revision}.txt")


def package_texts(package, apache):
    directory = Path(package["manifest_path"]).parent
    terms, notices = [], []
    for path in sorted(directory.iterdir()):
        if not path.is_file():
            continue
        name = path.name.lower()
        if name.startswith(("license", "licence", "copying")):
            terms.append(text(path))
        elif name.startswith(("copyright", "notice")):
            notices.append(text(path))
    if terms:
        # siphasher's COPYING includes attribution and refers to Apache-2.0
        # by URL. Include the same full text as the other Apache packages.
        if package["name"] == "siphasher" and apache:
            terms.append(apache)
        return terms + notices

    # These Cargo archives omit their workspace-wide license file. A dependency
    # upgrade must supply fresh reviewed text from the actual source revision.
    name = package["name"]
    repo = package.get("repository")
    if repo == "https://github.com/mozilla/uniffi-rs" and (name == "uniffi" or name.startswith("uniffi_")):
        project = "uniffi-rs"
    elif repo == "https://github.com/madsmtm/objc2" and name in ("objc2-io-kit", "objc2-core-foundation"):
        project = "objc2"
    else:
        raise ValueError(f"missing upstream terms for {name} {package['version']}")
    revision = json.loads((directory / ".cargo_vcs_info.json").read_text())["git"]["sha1"]
    terms.append(upstream(project, revision))
    if project == "objc2":
        # The workspace notice lists Apache-2.0 among its options. Include
        # the complete standard terms already present in the locked graph.
        if not apache or "Apache-2.0" not in package["license"]:
            raise ValueError("missing Apache-2.0 terms for objc2")
        terms.append(apache)
    return terms + notices


def render(metadata):
    packages = sorted(
        (p for p in metadata["packages"] if (p.get("source") or "").startswith("registry")),
        key=lambda p: (p["name"], p["version"]),
    )
    if not packages:
        raise ValueError("empty macOS registry dependency graph")
    apache = None
    for package in packages:
        if package["name"] == "bitflags":
            apache = text(Path(package["manifest_path"]).with_name("LICENSE-APACHE"))
            if "END OF TERMS AND CONDITIONS" not in apache or "Version 2.0" not in apache:
                raise ValueError("expected complete Apache-2.0 text")

    owners = defaultdict(set)
    for package in packages:
        for body in package_texts(package, apache):
            owners[body].add(f"{package['name']} {package['version']}")
    pins = json.loads((ROOT / "macos/Package.resolved").read_text())["pins"]
    if len(pins) != 1 or pins[0]["location"] != "https://github.com/sparkle-project/Sparkle":
        raise ValueError("review changed SwiftPM dependencies")
    state = pins[0]["state"]
    owners[upstream("Sparkle", state["revision"])].add(f"Sparkle {state['version']}")

    print("\n## Upstream license texts\n")
    print(f"The locked arm64 macOS graph contains {len(packages)} registry packages.")
    print("The texts below include build dependencies and Sparkle. Identical texts appear once.")
    for body, names in owners.items():
        print("\n### " + ", ".join(sorted(names)) + "\n")
        # Markdown indented code blocks keep legal text literal, including
        # embedded links, headers, backticks and markup from the upstream file.
        print("\n".join("    " + line if line else "" for line in body.splitlines()))


if __name__ == "__main__":
    try:
        render(json.loads(Path(sys.argv[1]).read_text()))
    except (ValueError, KeyError, OSError) as exc:
        sys.exit(f"third-party notices: {exc}")
