#!/usr/bin/env python3
"""Verify deployed pages and the release router without downloading payloads."""

from contextlib import ExitStack
import signal
import subprocess
import sys


MAX_HEADS = 4
PAGES = (
    "", "assets/aetower-app-icon-preview.png", "changelog/", "docs/",
    "docs/cli/", "docs/mcp/", "docs/mcp-tools/", "docs/getting-started/",
    "privacy/", "security/", "vs/activity-monitor/", "ai-agent-monitoring/",
    "sitemap.xml", "llms.txt", "robots.txt",
)
APPCAST = "releases/appcast.xml"


def start_head(stack, url, *, headers=False):
    args = ["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", "-I"]
    if headers:
        args.extend(["-D", "-"])
    try:
        process = stack.enter_context(subprocess.Popen([*args, "--", url], stdout=subprocess.PIPE))
    except OSError as error:
        print(f"curl: {error.strerror}", file=sys.stderr)
        raise SystemExit(127 if isinstance(error, FileNotFoundError) else 126) from error

    # ExitStack calls this before Popen closes the pipe and waits for the child.
    def cancel():
        if process.poll() is None:
            process.kill()

    stack.callback(cancel)
    return process


def response(process):
    output, _ = process.communicate()
    if process.returncode:
        code = process.returncode
        raise SystemExit(code if code > 0 else 128 - code)
    return output.decode("utf-8", errors="replace").rstrip("\n")


def check(base, project):
    for start in range(0, len(PAGES), MAX_HEADS):
        with ExitStack() as stack:
            checks = [
                (path, start_head(stack, f"{base}/{path}"))
                for path in PAGES[start:start + MAX_HEADS]
            ]
            for path, process in checks:
                code = response(process)
                print(f"  {code} /{path}", flush=True)
                if code != "200":
                    print(f"smoke check failed: /{path}", file=sys.stderr)
                    return 1

    # curl appends the status after the header dump. Ignore any proxy or interim response.
    with ExitStack() as stack:
        raw = response(start_head(stack, f"{base}/{APPCAST}", headers=True))
    headers, _, code = raw.rpartition("\n")
    final = headers.replace("\r", "").rstrip("\n").split("\n\n")[-1]
    marks = [line.partition(":")[2].strip() for line in final.splitlines()
             if line.lower().startswith("x-aetower-release-router:")]
    marker = "\n".join(marks)
    print(f"  {code} /{APPCAST} (router={marker or 'none'})", flush=True)
    if code != "200" or marker != "1":
        print(f"APPCAST TRIPWIRE FAILED: /{APPCAST} is not being served by the release router", file=sys.stderr)
        print(f"rollback: dashboard deployment-rollback on {project}, or redeploy the release router", file=sys.stderr)
        return 1
    print(f"website deployed to {project}")
    return 0


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, interrupted)
    sys.exit(check(*sys.argv[1:]))
