"""Check release inputs before running build or signing tools. Never log values."""
from __future__ import annotations

import os
import re
import sys
from urllib.parse import parse_qsl, urljoin, urlsplit


SIGNING = ("NOTARIZE", "STAPLE")
APP = (*SIGNING, "INCLUDE_PRIVILEGED_HELPER", "PACKAGE_LOAD_NOTARIZATION", "CLEAN_BUILD")
INSTALLERS = {"dmg": "DMG_ALLOW_UNSTYLED", "pkg": "ALLOW_UNSIGNED_PKG"}
PREFLIGHT = (
    *APP, "REQUIRE_ENDPOINT_SECURITY", "REQUIRE_SPARKLE", "REQUIRE_FINAL_METADATA",
    "REQUIRE_CLEAN_WORKTREE", *INSTALLERS.values(),
    "NOTARIZE_DMG", "STAPLE_DMG", "NOTARIZE_PKG", "STAPLE_PKG",
)
PRIVATE_PARAMETER = re.compile(
    r"(?:^|[-_])(?:auth|authorization|(?:access|refresh|auth|id)?token|(?:api)?key|"
    r"credential|password|(?:client)?secret|sig|signature|jwt)$", re.I
)


def public_feed(value):
    # Local packages can omit Sparkle. A configured URL ships in public Info.plist.
    if not value:
        return True
    if any(c.isspace() or not c.isprintable() or c == "\\" for c in value):
        return False
    try:
        url = urlsplit(value)
        if url.scheme != "https" or not url.hostname or url.username is not None or url.port == 0:
            return False
    except ValueError:
        return False
    return not any(
        PRIVATE_PARAMETER.search(key)
        for component in (url.query, url.fragment)
        for key, _ in parse_qsl(component, keep_blank_values=True)
    )


def release_url(value: str, *, relative_to: str | None = None) -> str:
    """Resolve a Sparkle archive relative to its feed, or require an absolute URL."""
    if not value:
        raise ValueError("Missing release URL")
    try:
        resolved = urljoin(relative_to, value) if relative_to else value
    except ValueError:
        raise ValueError("Malformed release URL") from None
    if not public_feed(resolved):
        raise ValueError("Release URLs must use HTTPS without credentials")
    return resolved


def check(scope, env):
    if scope in INSTALLERS:
        # Standalone installers already prefer a nonempty per-format override.
        switches = [INSTALLERS[scope]]
        for base in SIGNING:
            override = f"{base}_{scope.upper()}"
            switches.append(override if env.get("AETOWER_" + override) else base)
    else:
        switches = {"preflight": PREFLIGHT, "app": APP}[scope]
        if not public_feed(env.get("AETOWER_APPCAST_URL")):
            print("AETOWER_APPCAST_URL must be a public HTTPS URL without credentials", file=sys.stderr)
            return 2
    for switch in switches:
        name = "AETOWER_" + switch
        # Empty and unset use the existing shell defaults.
        if env.get(name, "") not in {"", "0", "1"}:
            print(f"{name} must be 0 or 1", file=sys.stderr)
            return 2
    return 0


if __name__ == "__main__":
    sys.exit(check(sys.argv[1], os.environ))
