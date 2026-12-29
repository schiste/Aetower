"""Exercise release notices entirely offline, including a failed replacement."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class NoticeGenerationTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="notices ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.cargo = self.root / "cargo"
        self.cargo.write_text(
            '#!/bin/sh\nset -eu\n'
            'case "$*" in *"--locked"*) ;; *) exit 18 ;; esac\n'
            'case "$*" in *"--filter-platform aarch64-apple-darwin"*) cat "$TARGET" ;; '
            '*) cat "$ALL" ;; esac\n'
        )
        self.cargo.chmod(0o755)
        self.out = self.root / "out" / "notice.md"
        self.out.parent.mkdir()
        self.out.write_text("previous")
        self.target = self.root / "mac.json"
        self.inventory = self.root / "all.json"
        self.packages = []
        for name in ("alpha", "beta", "nonmac"):
            folder = self.root / name
            folder.mkdir()
            self.packages.append(dict(name=name, version="1", source="registry+fixture",
                                      manifest_path=str(folder / "Cargo.toml"), license="MIT"))
        self.inventory.write_text(json.dumps(dict(packages=self.packages, workspace_members=[])))
        self.target.write_text(json.dumps(dict(packages=self.packages[:2])))
        for name in ("alpha", "beta"):
            (self.root / name / "LICENSE").write_text("shared fixture terms\n")

    def generate(self, **overrides):
        return subprocess.run(
            ["sh", str(ROOT / "scripts/generate-third-party-notices.sh")],
            env={**os.environ, "CARGO_BIN": str(self.cargo), "TARGET": str(self.target),
                 "ALL": str(self.inventory), "AETOWER_THIRD_PARTY_NOTICES_PATH": str(self.out), **overrides},
            capture_output=True, text=True, timeout=5,
        )

    def test_inventory_texts_and_private_paths(self):
        (self.root / "beta/NOTICE").write_text("attribution fixture")
        result = self.generate()
        self.assertEqual(result.returncode, 0, result.stderr)
        notice = self.out.read_text()
        self.assertIn("## Upstream license texts", notice)
        self.assertIn("nonmac", notice)
        self.assertIn("Andy Matuschak", notice)
        self.assertEqual(notice.count("shared fixture terms"), 1)
        self.assertIn("attribution fixture", notice)
        self.assertNotIn(str(self.root), notice)

    def test_missing_or_unreviewed_licenses_leave_prior_notice_intact(self):
        (self.root / "alpha/LICENSE").unlink()
        (self.root / "alpha/NOTICE").write_text("only attribution, no terms")
        for revision in (None, "0" * 40):
            if revision:
                self.packages[0].update(name="uniffi", repository="https://github.com/mozilla/uniffi-rs")
                (self.root / "alpha/.cargo_vcs_info.json").write_text(json.dumps({"git": {"sha1": revision}}))
                self.target.write_text(json.dumps(dict(packages=self.packages[:2])))
            result = self.generate()
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(self.out.read_text(), "previous")

    def test_partial_inventory_is_not_published(self):
        jq = self.root / "jq"
        jq.write_text("""#!/bin/sh
if [ "$1" = -r ]; then
    echo "partial inventory"
    exit 23
fi
exec jq "$@"
""")
        jq.chmod(0o755)
        result = self.generate(JQ_BIN=str(jq))
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.out.read_text(), "previous")
