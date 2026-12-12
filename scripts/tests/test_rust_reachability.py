"""Exercise the pre-build gate without compiling a fixture."""

from pathlib import Path
import runpy
import tempfile
import unittest


CHECK = runpy.run_path(str(Path(__file__).parents[1] / "check-rust-reachability.py"))["check"]


class RustReachabilityTests(unittest.TestCase):
    def test_workspace_references_and_synthetic_violations(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Cargo.toml").write_text(
                '[workspace]\nmembers = ["policy", "aetower-ffi"]\n'
            )
            for name in ("policy", "aetower-ffi"):
                (root / name / "src").mkdir(parents=True)
                (root / name / "Cargo.toml").write_text(f'[package]\nname = "{name}"\n')
            source = root / "policy/src/lib.rs"
            source.write_text("pub fn used_by_bridge() {}\n")
            (root / "aetower-ffi/src/lib.rs").write_text(
                "pub fn swift_entry() { policy::used_by_bridge(); }\n"
            )
            self.assertEqual(CHECK(root), [])

            with (root / "Cargo.toml").open("a") as out:
                out.write('[workspace.dependencies]\nunused-shared = "1"\n')
            with source.open("a") as out:
                out.write('// orphan\npub fn orphan() {}\n#[allow(dead_code)]\nfn hidden() {}\n')
                out.write('const LABEL: &str = r#"orphan unused_dep"#;\n')
            with (root / "policy/Cargo.toml").open("a") as out:
                out.write('[dependencies]\nunused-dep = "1"\n')
            self.assertCountEqual(
                CHECK(root),
                [
                    f"{root}/Cargo.toml: unused workspace dependency unused-shared",
                    f"{source}:3: unreferenced export orphan",
                    f"{source}:4: remove dead_code suppression",
                    f"{root}/policy/Cargo.toml: unreferenced dependencies entry unused-dep",
                ],
            )
