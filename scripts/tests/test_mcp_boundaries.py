"""Catch dispatch and transport paths that bypass MCP boundary validation."""

import re
import unittest
from pathlib import Path


SRC = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src"


def unguarded_dispatch(body):
    guard = re.search(r"self\.validate_arguments\(\s*&arguments\s*\)\?", body)
    dispatch = re.search(r"\bmatch\s+self\.handler\b", body)
    return not guard or not dispatch or guard.start() > dispatch.start()


class McpBoundaryTests(unittest.TestCase):
    def test_synthetic_bypass(self):
        guard = "self.validate_arguments(&arguments)?;"
        dispatch = "match self.handler { ToolHandler::NoArgs(handler) => handler(server) }"
        self.assertTrue(unguarded_dispatch(dispatch))
        self.assertTrue(unguarded_dispatch(dispatch + guard))
        self.assertFalse(unguarded_dispatch(guard + dispatch))

    def test_validate_before_either_handler(self):
        code = (SRC / "tools/descriptors.rs").read_text()
        start = code.index("fn call(")
        body = code[start:code.index("\n    }", start)]
        self.assertFalse(unguarded_dispatch(body), "validate tool arguments before dispatch")

    def test_transport_boundaries(self):
        code = (SRC / "transport.rs").read_text()
        for function, decoder in [
            ("request_once", "decode_response(response)"),
            ("call_tool", "decode_tool_result(result)"),
        ]:
            with self.subTest(function=function):
                start = code.index(f"fn {function}(")
                body = code[start:code.index("\n}", start)]
                self.assertTrue(body.rstrip().endswith(decoder), f"{function} must use {decoder}")
