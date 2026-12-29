"""Guard the hosted preflight and exercise local selection with fake tools."""
from pathlib import Path
import os
import re
import textwrap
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
        r'^        run: sh scripts/ci-local\.sh --mode pre-push --push-stdin-file "\$RUNNER_TEMP/batch\.refs"$',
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


def check_batch(native, fast):
    events = native.partition("\non:\n")[2].split("\npermissions:", 1)[0]
    keys = re.findall(r"^  ([\w-]+):", events, re.M)
    push = events.partition("  push:\n")[2].split("\n  workflow_dispatch:", 1)[0]
    if keys != ["push", "workflow_dispatch"] or push.strip() != 'tags: ["**"]':
        raise AssertionError("reserve macOS for tags and integration batches")
    if ("runs-on: ${{ inputs.intel && 'macos-15-intel' || 'macos-15' }}" not in native
            or native.count("runs-on:") != 1 or "matrix:" in native
            or "type: boolean\n        default: false" not in events):
        raise AssertionError("require a single allowlisted runner")
    if "on: pull_request" not in fast or "macos-" in fast or "cancel-in-progress: true" not in fast:
        raise AssertionError("use one supersedable Linux check per PR")
    for command in ("scripts.tests.test_dependency_policy", "scripts/check-crate-layers.py",
                    "scripts/check-swift-targets.py", 'quality-guard.py --mode pre-push --diff-base "$BASE"'):
        if command not in fast:
            raise AssertionError("missing fast check " + command)


class BundledGate(unittest.TestCase):
    def test_batch_events(self):
        fast = (ROOT / ".github/workflows/clones.yml").read_text()
        check_batch(WORKFLOW, fast)
        with self.assertRaisesRegex(AssertionError, "allowlisted"):
            check_batch(WORKFLOW.replace("macos-15-intel", "self-hosted"), fast)
        for event in ("  pull_request:\n", "  push:\n    branches: [master]\n"):
            with self.subTest(event=event), self.assertRaisesRegex(AssertionError, "reserve macOS"):
                check_batch(WORKFLOW.replace("  push:\n", event + "  push:\n"), fast)

    def test_intel_install(self):
        self.assertIn("if: runner.arch == 'X64'", WORKFLOW)
        self.assertIn("sh scripts/install-intel-tools.sh", WORKFLOW)
        installer = (ROOT / "scripts/install-intel-tools.sh").read_text()
        self.assertIn("shasum -a 256 -c", installer)
        self.assertIn("--only-binary=:all: --require-hashes", installer)
        self.assertNotIn("brew install", installer)
        pins = (ROOT / "scripts/semgrep-intel.txt").read_text().splitlines()
        for pin in pins:
            if pin and not pin.startswith("#"):
                self.assertRegex(pin, r"^[\w.-]+==[\w.-]+ --hash=sha256:[a-f0-9]{64}$")
        self.assertTrue(any(line.startswith("semgrep==") for line in pins))

    def test_batch_range(self):
        step = WORKFLOW.split("      - name: Check the complete integration range\n", 1)[1]
        script = textwrap.dedent(step.split("        run: |\n", 1)[1].split("\n\n", 1)[0])
        with tempfile.TemporaryDirectory() as tmp:
            def git(*args):
                return subprocess.check_output(["git", *args], cwd=tmp, text=True, env=env).strip()

            env = {"PATH": os.environ["PATH"], "HOME": tmp, "RUNNER_TEMP": tmp,
                   "GIT_CONFIG_NOSYSTEM": "1", "GITHUB_EVENT_NAME": "workflow_dispatch"}
            git("init", "--quiet", "--template=")
            ids = []
            for name in ("before", "first", "second"):
                git("-c", "user.name=CI", "-c", "user.email=ci@example.org",
                    "commit", "--allow-empty", "-qm", name)
                ids.append(git("rev-parse", "HEAD"))
            env["GITHUB_SHA"] = ids[-1]
            tools = Path(tmp, "scripts")
            tools.mkdir()
            (tools / "quality-guard.py").write_text(
                "import sys\nassert sys.argv[1:] == ['--mode', 'pre-push', '--diff-base', '" + ids[0] + "']\n")
            for base in ("", "HEAD~2", ids[-1], "0" * 40, ids[0]):
                result = subprocess.run(["bash", "-eo", "pipefail", "-c", script], cwd=tmp,
                                        env={**env, "BASE": base}, capture_output=True, text=True)
                self.assertEqual(result.returncode == 0, base == ids[0], result.stderr)
            refs = Path(tmp, "batch.refs")
            self.assertEqual(refs.read_text().split(), ["HEAD", ids[-1], "BASE", ids[0]])
            for tagged in (False, True):
                if tagged:
                    git("tag", "previous", ids[0])
                refs.unlink()
                subprocess.run(["bash", "-eo", "pipefail", "-c", script], cwd=tmp,
                               env={**env, "GITHUB_EVENT_NAME": "push"}, check=True)
                self.assertEqual(refs.read_text().split()[-1], ids[0])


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
