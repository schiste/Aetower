"""MCP documentation consumes CLI JSON and local sidecars, never live tools in CI."""
import ast
import json
from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock, patch


SCRIPTS = Path(__file__).resolve().parents[1]
DOC = runpy.run_path(str(SCRIPTS / "generate-mcp-tools-doc.py"))
SITE = runpy.run_path(str(SCRIPTS / "build-site-pages.py"))


def unchecked_loads(source):
    tree = ast.parse(source)
    for fn in ast.walk(tree):
        if not isinstance(fn, ast.FunctionDef) or fn.name in {"decode_json", "parse_faq"}:
            continue
        for node in ast.walk(fn):
            if isinstance(node, ast.Call) and getattr(node.func, "attr", "") in {"load", "loads"}:
                yield node.lineno


class DocInputTests(unittest.TestCase):
    def test_decode_at_boundaries(self):
        self.assertEqual(list(unchecked_loads("def render():\n    return json.loads(text)")), [2])
        for name in ("generate-mcp-tools-doc.py", "build-site-pages.py"):
            with self.subTest(script=name):
                self.assertEqual(list(unchecked_loads((SCRIPTS / name).read_text())), [])

    def test_tool_envelopes(self):
        tool = {"name": "aetower_example", "description": "A tool",
                "inputSchema": {"properties": {"a": {"type": "string"}}, "required": ["a"]}}
        for payload in [[tool], {"tools": [tool]}]:
            self.assertEqual(DOC["parse_tools"](json.dumps(payload)), [tool])
        invalid = [{}, [False], [tool, tool], [{"name": 1}], [dict(tool, description=4)]]
        for schema in ([], {"required": "a"}, {"properties": {"a": 0}},
                       {"properties": {"a": {"enum": "bad"}}}):
            invalid.append([dict(tool, inputSchema=schema)])
        for payload in invalid:
            with self.assertRaises(ValueError):
                DOC["parse_tools"](json.dumps(payload))

    def test_cache_and_seed_shapes(self):
        self.assertTrue(DOC["load_examples_cache"]())
        with self.assertRaises(ValueError):
            DOC["parse_cache"]('{"example":{"args":[], "output":{}}}')
        for snapshot in [[{}], {"entities": ["first"]}, {"entities": [{"components": [1]}]}]:
            with patch.dict(DOC["seed_values"].__globals__, call_tool=lambda *args: snapshot):
                with self.assertRaises(ValueError):
                    DOC["seed_values"]()

    def test_seed_aliases_and_inventory(self):
        snapshot = {"entities": [{"entity_id": "sample", "components": [{"process_id": 41}]}]}
        inventory = {"repository_inventory": [{"root": "/sample"}]}
        fixtures = Mock(side_effect=[{"snapshot": snapshot}, inventory])
        with patch.dict(DOC["seed_values"].__globals__, call_tool=fixtures):
            seeds = DOC["seed_values"]()
        self.assertEqual((seeds["entity_id"], seeds["pid"], seeds["repo_root"]), ("sample", 41, "/sample"))
        with patch.dict(DOC["seed_values"].__globals__,
                        call_tool=Mock(side_effect=[snapshot, {"repositories": ["bad"]}])):
            with self.assertRaisesRegex(ValueError, "repositories"):
                DOC["seed_values"]()

    def test_faq_fields_and_lossless_script_data(self):
        for value in [{}, [{"q": "Q"}], [{"q": "Q", "a": 42}], [{"q": "", "a": "A"}]]:
            with self.assertRaises(ValueError):
                SITE["parse_faq"](json.dumps(value))
        question = "Which </script> element?"
        raw = SITE["faq_jsonld"]([(question, "example")])
        self.assertEqual(raw.count("</script>"), 1)
        data = json.loads(raw.split(">", 1)[1].split("</script>", 1)[0])
        self.assertEqual(data["mainEntity"][0]["name"], question)
