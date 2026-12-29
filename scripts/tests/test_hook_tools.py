"""Exercise hook installation with a private PATH and no real Git configuration."""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import tomllib
import unittest


ROOT = Path(__file__).resolve().parents[2]
RUST = tomllib.loads((ROOT / "rust-toolchain.toml").read_text())["toolchain"]["channel"]
DENY = re.search(r'CARGO_DENY_VERSION: "([^"]+)"',
                 (ROOT / ".github/workflows/quality.yml").read_text()).group(1)
TOOLS = ("git", "cargo", "rustc", "cargo-deny", "python3", "node", "xcrun", "swift",
         "swiftc", "swiftlint", "semgrep", "shellcheck", "gitleaks", "jq", "rg")


class HookToolTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name) / "fixture checkout"
        self.bin = self.root / "bin"
        self.bin.mkdir(parents=True)
        for path in ("scripts/install-hooks.sh", "rust-toolchain.toml",
                     ".github/workflows/quality.yml"):
            (self.root / path).parent.mkdir(exist_ok=True, parents=True)
            shutil.copyfile(ROOT / path, self.root / path)
        self.writes = self.root / "writes"
        for tool in ("dirname", "sed"):
            (self.bin / tool).symlink_to(shutil.which(tool))
        for tool in (*TOOLS, "chmod"):
            fake = self.bin / tool
            fake.write_text("""#!/bin/sh
name=${0##*/}
case "$name $*" in
    "$FAIL"*) [ -z "$FAIL" ] || exit 1 ;;
esac
case "$name $*" in
    "git "*config*|chmod*) printf '%s\\n' "$name $*" >>"$WRITES" ;;
    "cargo-deny --version") echo "cargo-deny $DENY" ;;
    "rustc --version") echo "rustc $RUST (fixture)" ;;
    "xcrun --sdk macosx --show-sdk-version") echo "$SDK" ;;
    *"swift --version") echo "Apple Swift version $SWIFT" ;;
esac
""")
            fake.chmod(0o755)

    def install(self, fail="", **versions):
        return subprocess.run(
            ["/bin/sh", str(self.root / "scripts/install-hooks.sh")],
            cwd=self.bin, text=True, timeout=5, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            env={"PATH": str(self.bin), "WRITES": str(self.writes), "FAIL": fail,
                 "DENY": DENY, "RUST": RUST, "SDK": "15.0", "SWIFT": "6.0", **versions},
        )

    def test_missing_tools_are_reported_before_any_writes(self):
        for name in TOOLS:
            (self.bin / name).unlink()
        run = self.install()
        self.assertNotEqual(run.returncode, 0)
        self.assertFalse(self.writes.exists(), run.stdout)
        for name in TOOLS:
            self.assertRegex(run.stdout, rf"(?m)\b{re.escape(name)}\s")
        self.assertIn(f"cargo install cargo-deny --version {DENY} --locked", run.stdout)
        self.assertIn(f"rustup toolchain install {RUST}", run.stdout)
        self.assertNotIn("hooks installed", run.stdout)

    def test_unusable_components_block_setup(self):
        for probe in ("cargo fmt", "cargo clippy", "cargo-deny --version",
                      "xcrun --sdk macosx", "python3 -c", "node -e"):
            with self.subTest(probe=probe):
                run = self.install(probe)
                self.assertNotEqual(run.returncode, 0, run.stdout)
                self.assertFalse(self.writes.exists(), run.stdout)

    def test_outdated_xcode_blocks_setup(self):
        for override in ({"SDK": "14.5"}, {"SWIFT": "5.10"}):
            with self.subTest(override=override):
                run = self.install(**override)
                self.assertNotEqual(run.returncode, 0, run.stdout)
                self.assertIn("Select Xcode", run.stdout)
                self.assertFalse(self.writes.exists(), run.stdout)

    def test_local_pin_drift_reports_ci_versions(self):
        run = self.install(DENY="0.18.0", RUST="1.91.0")
        self.assertEqual(run.returncode, 0, run.stdout)
        self.assertIn(f"cargo install cargo-deny --version {DENY} --locked", run.stdout)
        self.assertIn(f"rustup toolchain install {RUST}", run.stdout)

    def test_success_installs_once(self):
        run = self.install()
        self.assertEqual(run.returncode, 0, run.stdout)
        self.assertNotIn("To match CI", run.stdout)
        chmod, git = self.writes.read_text().splitlines()
        self.assertIn(".githooks/pre-push", chmod)
        self.assertEqual(git, f"git -C {self.root} config core.hooksPath .githooks")
        self.assertIn("sh scripts/build-rust.sh", run.stdout)

    def test_contributor_commands_match_ci(self):
        readme = (ROOT / "README.md").read_text()
        self.assertIn("(CONTRIBUTING.md)", readme)
        guide = (ROOT / "CONTRIBUTING.md").read_text()
        for text in (readme, guide):
            self.assertIn("sh scripts/test-rust-workspace.sh", text)
            self.assertNotIn("cargo test --locked --manifest-path rust/Cargo.toml --workspace\n", text)
            self.assertLess(text.index("sh scripts/build-rust.sh"), text.index("swift test"))
        for command in (f"rustup toolchain install {RUST}",
                        f"cargo install cargo-deny --version {DENY} --locked",
                        "cargo deny fetch db --config ../deny.toml",
                        "-p aetower-mcp -- --test-threads=1"):
            self.assertIn(command, guide)
