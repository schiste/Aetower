"""Guard the hosted preflight and exercise local selection with fake tools."""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest


ROOT = Path(__file__).resolve().parents[2]
RUNNER = (ROOT / "scripts/ci-local.sh").read_text()
WORKFLOW = (ROOT / ".github/workflows/quality.yml").read_text()


def check_runner(runner):
    if "--ignore" in runner or "RUSTSEC-" in runner:
        raise AssertionError("cargo audit exceptions must come from deny.toml")
    if 'run "cargo audit" sh "$ROOT/scripts/check-dependencies.sh" --audit' not in runner:
        raise AssertionError("missing shared audit policy")
    if ('run "cargo deny" sh "$ROOT/scripts/check-dependencies.sh"' not in runner
            or not re.search(r"^    run_full_dependency_policy\n    run_build_pipeline_tests$", runner, re.M)):
        raise AssertionError("cargo deny must precede compiler tests")


def check_workflow(workflow):
    # Require explicit, blocking steps in this workflow's macOS job. In
    # particular the database refresh must sit outside the install/cache miss.
    steps = re.split(r"^      - name: ", workflow, flags=re.M)[1:]
    needed = [
        r"^          cargo deny fetch db --config \.\./deny\.toml\n        working-directory: rust$",
        r"^        run: sh scripts/check-dependencies\.sh$",
        r"^        run: sh scripts/ci-local\.sh --mode pre-push$",
    ]
    for requirement in needed:
        for index, step in enumerate(steps):
            if re.search(requirement, step, re.M):
                if re.search(r"^        (if|continue-on-error):", step, re.M):
                    raise AssertionError("dependency policy step must be unconditional and blocking")
                steps = steps[index + 1:]
                break
        else:
            raise AssertionError("expected fresh advisory DB, preflight and unfiltered pre-push in order")


class DependencyGate(unittest.TestCase):
    def test_registry_withdrawals_are_blocking(self):
        policy = tomllib.loads((ROOT / "deny.toml").read_text())
        self.assertEqual(policy["advisories"]["yanked"], "deny")

    def test_policy(self):
        check_runner(RUNNER)
        check_workflow(WORKFLOW)

    def test_negative_controls(self):
        with self.assertRaisesRegex(AssertionError, "exceptions"):
            check_runner("cargo audit --ignore RUSTSEC-2000-0000")
        for old, new in [
            ("cargo deny fetch db", "echo stale"),
            ("run: sh scripts/check-dependencies.sh", "if: false\n        run: sh scripts/check-dependencies.sh"),
            ("run: sh scripts/check-dependencies.sh", "run: true"),
            ("--mode pre-push", '--mode pre-push --skip "cargo deny"'),
            ("run: sh scripts/ci-local.sh", "continue-on-error: true\n        run: sh scripts/ci-local.sh"),
        ]:
            with self.subTest(old=old), self.assertRaises(AssertionError):
                check_workflow(WORKFLOW.replace(old, new))


class DependencyPolicy(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="dependency policy ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        (self.root / "rust").mkdir()
        scripts = self.root / "scripts"
        scripts.mkdir()
        for name in ("ci-local.sh", "check-dependencies.sh", "build-settings.sh", "swift-quality-checks.sh"):
            shutil.copyfile(ROOT / "scripts" / name, scripts / name)
        self.policy = self.root / "deny.toml"
        shutil.copyfile(ROOT / "deny.toml", self.policy)
        self.events = self.root / "events"
        self.bin = self.root / "tools"
        self.bin.mkdir()
        # A closed PATH keeps missing optional tools independent of the host.
        for name in ("sh", "date", "dirname", "mkdir", "mktemp", "grep", "awk", "rm"):
            (self.bin / name).symlink_to(shutil.which(name))
        (self.bin / "python3").symlink_to(sys.executable)
        for name in ("git", "gitleaks", "swiftlint", "cargo-audit"):
            self.stub(name, "exit 0")
        self.stub("cargo", '''case "$1" in
    tree) echo "aetower-ffi v1.0" ;;
    audit) printf '%s\\n' "$@" >> "$EVENTS"; exit "${AUDIT_STATUS:-0}" ;;
    *) exit 98 ;;
esac''')
        self.stub("cargo-deny", 'echo deny >> "$EVENTS"; exit "${DENY_STATUS:-0}"')

    def stub(self, name, body):
        tool = self.bin / name
        tool.write_text("#!/bin/sh\nset -eu\n" + body + "\n")
        tool.chmod(0o755)

    def invoke(self, mode="full", include="cargo deny,cargo audit", skip="", status=0, **env):
        self.events.write_text("")
        result = subprocess.run(
            ["sh", "scripts/ci-local.sh", "--mode", mode, "--include", include, "--skip", skip],
            cwd=self.root, timeout=5, text=True, capture_output=True,
            env=dict(PATH=str(self.bin), HOME=str(self.root), TMPDIR=str(self.root), EVENTS=str(self.events),
                     AETOWER_BUILD_JOBS="1", AETOWER_CI_LOGGING_ACTIVE="1", **env),
        )
        self.assertEqual(result.returncode, status, result.stdout + result.stderr)
        return self.events.read_text().splitlines()

    def test_only_reviewed_advisories_are_passed_as_individual_arguments(self):
        args = ["audit", "--file", str(self.root / "rust/Cargo.lock")]
        entries = tomllib.loads(self.policy.read_text())["advisories"]["ignore"]
        ignored = [arg for item in entries for arg in ("--ignore", item["id"])]
        self.assertEqual(self.invoke(), ["deny", *args, *ignored])
        self.policy.write_text('[advisories]\nignore=[{id="RUSTSEC-2000-0000",reason="test $(ignored)"}]\n')
        self.assertEqual(self.invoke(include="cargo audit"), [*args, "--ignore", "RUSTSEC-2000-0000"])
        self.policy.write_text("[advisories]\nignore=[]\n")
        self.assertEqual(self.invoke(status=18, AUDIT_STATUS="18"), ["deny", *args])

    def test_bad_policy_never_executes_audit(self):
        for invalid in ("[", "{}", '["RUSTSEC-2000-0000"]', '[{id="RUSTSEC-2000-0000",reason=" "}]',
                        '[{id="RUSTSEC-2000-0000 --ignore OTHER",reason="test"}]'):
            with self.subTest(invalid=invalid):
                self.policy.write_text(f"[advisories]\nignore={invalid}")
                self.assertEqual(self.invoke(include="cargo audit", status=1), [])

    def test_modes_filters_and_missing_tools(self):
        self.assertEqual(self.invoke(mode="pre-push"), ["deny"])
        self.assertEqual(self.invoke(status=7, DENY_STATUS="7"), ["deny"])
        self.policy.unlink()
        self.assertEqual(self.invoke(skip="cargo audit"), ["deny"])
        self.assertEqual(self.invoke(include="cargo audit", status=1), [])
        (self.bin / "cargo-audit").unlink()
        self.assertEqual(self.invoke(), ["deny"])
        (self.bin / "cargo-deny").unlink()
        self.assertEqual(self.invoke(status=1), [])
