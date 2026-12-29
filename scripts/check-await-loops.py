"""Detect serial awaits in braced Swift and release Worker loops."""
from collections import Counter
from pathlib import Path
import re
import sys


ROOT = Path(__file__).resolve().parents[1]
# Each listed operation is part of a paced poll or a dependent transition.
# Use counted call sites so an additional call in the same file still fails.
POLLING = {
    "AppState.swift": (
        "publisher.storageSituationPollRoots", "publisher.storageSituationPollRoots",
        "publisher.publishStorageSituation", "publisher.publishStorageSituation",
        "publisher.storageBacklogDrainDecision", "publisher.publishStorageBacklogDrainStatus",
        "publisher.publishStorageBacklogDrainStatus",
    ),
    "StorageScanController.swift": (
        "publisher.phase", "publisher.begin", "execute", "publisher.phase",
        "StorageHygieneDecodePipeline.prepare", "publisher.publishPrepared",
    ),
    "GitHubOAuthConnectorView.swift": ("client.pollAccessToken", "store"),
    "BrowserAttributionSetup.swift": ("probe",),
}
TOKENS = re.compile(
    r'//[^\n]*|/\*.*?\*/|""".*?"""|"(?:\\.|[^"\\])*"|'
    r"['\x60](?:\\.|[^'\x60\\])*['\x60]|"
    r"\b(?:for|while|repeat)\b(?!\s*:)|[{}]|\bawait\s+([\w.]+|\S)",
    re.S,
)


def violations(path, source):
    if "await" not in source:
        return
    stack = []
    remaining = Counter(POLLING.get(path.name, ()))
    pending = False
    for token in TOKENS.finditer(source):
        value = token[0]
        if value in ("for", "while", "repeat"):
            pending = True
        elif value == "{":
            stack.append(pending)
            pending = False
        elif value == "}":
            if stack:
                stack.pop()
            pending = False
        elif token[1] and any(stack):
            operation = token[1]
            if operation == "Task.sleep":
                continue
            if remaining[operation]:
                remaining[operation] -= 1
                continue
            line = source.count("\n", 0, token.start()) + 1
            yield f"{path}:{line} serial await of {operation} in loop"


def scan():
    for folder, pattern in (("macos/Sources", "*.swift"), ("infra/release-router/src", "*.js")):
        for path in sorted((ROOT / folder).rglob(pattern)):
            yield from violations(path.relative_to(ROOT), path.read_text())


if __name__ == "__main__":
    failures = list(scan())
    for message in failures:
        print(message, file=sys.stderr)
    sys.exit(bool(failures))
