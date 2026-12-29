"""Keep byte units and compatibility rounding out of individual adapters."""
from pathlib import Path
import re
import unittest


CRATES = Path(__file__).resolve().parents[2] / "rust/crates"
STYLES = {
    "aetower-core/src/engine.rs": "Engine",
    "aetower-core/src/adapters.rs": "Adapter",
    "aetower-ffi/src/lib.rs": "Bridge",
    "aetower-cli/src/table.rs": "CommandLine",
    "aetower-mcp/src/lib.rs": "Mcp",
    "aetower-mcp/src/reports/storage/mod.rs": "Storage",
}
DEFINITION = re.compile(r"\bfn (?:format|human)_bytes\([^)]*\)\s*->\s*String\s*\{(.*?)^\}", re.M | re.S)


def issues(relative, source):
    definitions = DEFINITION.findall(source)
    if relative not in STYLES:
        if definitions:
            yield f"{relative}: new byte formatter"
        return
    style = STYLES[relative]
    if len(definitions) != 1 or not re.fullmatch(
        rf"\s*aetower_byte_format::ByteStyle::{style}\.render\((?:bytes|value)\)\s*", definitions[0]
    ):
        yield f"{relative}: delegate to the {style} policy"


class ByteFormatTests(unittest.TestCase):
    def test_adapters(self):
        findings = [f"missing adapter {name}" for name in STYLES if not (CRATES / name).is_file()]
        for path in CRATES.glob("*/src/**/*.rs"):
            relative = path.relative_to(CRATES).as_posix()
            findings.extend(issues(relative, path.read_text()))
        self.assertFalse(findings, findings)

    def test_rejects_repeated_scaling_and_wrong_units(self):
        original = "fn human_bytes(bytes: u64) -> String {\n    bytes.to_string()\n}"
        path = "aetower-mcp/src/reports/storage/mod.rs"
        self.assertTrue(list(issues(path, original)))
        self.assertTrue(list(issues("aetower-other/src/lib.rs", original)))
        binary = original.replace("bytes.to_string()", "aetower_byte_format::ByteStyle::Mcp.render(bytes)")
        self.assertTrue(list(issues(path, binary)))
        self.assertFalse(list(issues(path, binary.replace("Mcp", "Storage"))))
