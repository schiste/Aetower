"""Both operator transports must reach the same native confirmation."""
from pathlib import Path
import unittest

MCP = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src"


def check(source, request, tool):
    if "require_operator_confirmation" in request or "privileged_helper_approved: envelope." in source:
        raise AssertionError("an envelope or optional flag may not grant authority")
    if ".claim(token)" not in tool:
        raise AssertionError("keep the MCP one-time claim")
    execution = source.split("fn build_process_action_with_context(", 1)[-1].split("pub fn process_action_json(", 1)[0]
    if "OperatorGrant::confirm(" not in execution or ".dispatch(" not in execution:
        raise AssertionError("require native consent in both execution paths")
    granted = execution.partition("OperatorGrant::confirm(")[2]
    if "let before_states = grant.execution_baseline(" not in granted.partition(".dispatch(")[0]:
        raise AssertionError("sample the Undo priority after confirmation")
    if source.count("run_process_action_command(") != 2 or "fn dispatch(self," not in source:
        raise AssertionError("consume the grant once")
    for marker in ("run_process_action_command(", "match Command::new(&helper_path)", "run_authorized_process_action("):
        index = source.find(marker)
        if index < 0 or "revalidate(" not in source[max(0, index - 250):index]:
            raise AssertionError("revalidate immediately before " + marker)


class ProcessConsentTests(unittest.TestCase):
    def test_operator_consent(self):
        check((MCP / "reports/process/process_action.rs").read_text(),
              (MCP / "lib.rs").read_text(), (MCP / "tools/process.rs").read_text())

    def test_synthetic_bypasses(self):
        with self.assertRaisesRegex(AssertionError, "authority"):
            check("", "require_operator_confirmation: bool", "")
        with self.assertRaisesRegex(AssertionError, "claim"):
            check("", "", "")
        with self.assertRaisesRegex(AssertionError, "native consent"):
            check("run_process_action_command()", "", ".claim(token)")
