"""Regression cases for the Swift usage gate, independent of an Apple SDK."""
from pathlib import Path
import runpy
import unittest


issues = runpy.run_path(str(Path(__file__).resolve().parents[1] / "check-swift-usage.py"))["issues"]


class SwiftUsageTests(unittest.TestCase):
    def test_unused_helpers_and_homonyms(self):
        sources = {
            Path("App.swift"): """private struct Card: View {
    @State private var stale: String?
    let trailing: Bool
    private func obsolete() {}
    var unused: Int { 42 }
    var body: some View { Text("stale unused") }
    func reset() { self.stale = nil } // obsolete()
}
let card = Card(trailing: true)
""",
            Path("Other.swift"): "func obsolete() {}\nobsolete()",
        }
        self.assertCountEqual(list(issues(sources)), [
            "App.swift:3: no Swift read of trailing",
            "App.swift:4: no Swift read of obsolete",
            "App.swift:5: no Swift read of unused",
        ])

    def test_field_and_function_with_same_name(self):
        sources = {Path("Row.swift"): """private struct RowModel {
    let extra: String
}
private func extra() -> String { "" }
let model = RowModel(extra: "text")
"""}
        self.assertEqual(len(list(issues(sources))), 2)

    def test_projections_interpolation_selectors_and_test_reads(self):
        sources = {
            Path("Card.swift"): r'''private struct Card: View {
    @State private var value = ""
    let label: String
    private var ready = false
    var body: some View { TextField("https://example/\(label)", text: $value) }
    private func action() {}
    func check() { print(ready == false, #selector(action)) }
}
private struct Payload: Codable {
    let key: Int
}
struct Model {
    var count: Int { 1 }
}
''',
            Path("Tests/Model.swift"): "print(model.count)",
        }
        self.assertEqual(list(issues(sources)), [])
