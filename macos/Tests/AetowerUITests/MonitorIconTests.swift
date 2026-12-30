import XCTest
@testable import AetowerUI

final class MonitorIconTests: XCTestCase {
    func testOnlyRecognizedAgentRowsUseProviderLogos() {
        XCTAssertEqual(MonitorAgentIcon(kind: .aiAgent, name: "Codex"), .chatgpt)
        XCTAssertEqual(MonitorAgentIcon(kind: .aiAgent, name: "Claude Code"), .claude)
        XCTAssertNil(MonitorAgentIcon(kind: .aiAgent, name: "Codex Helper"))
        XCTAssertNil(MonitorAgentIcon(kind: .app, name: "Codex"))
    }

    func testNestedHelperUsesContainingApplication() {
        let source = MonitorIconSource(
            path: "/Applications/My Browser.app/Contents/Helpers/X.app/Contents/MacOS/X",
            bundleID: "local.my-browser", pid: 1
        )
        XCTAssertEqual(source.applicationPath, "/Applications/My Browser.app")
        XCTAssertNil(source.registeredID)
    }

    func testIgnoresInvalidPathsAndMismatchedRunningProcesses() {
        for path in ["Fake.app", "/tmp/file.appdata", "/tmp/../Fake.app", "https://example.com/X.app"] {
            let source = MonitorIconSource(path: path, bundleID: nil, pid: 42)
            XCTAssertNil(source.applicationPath)
            XCTAssertFalse(source.matches(executable: "/other", identifier: nil))
        }
        let source = MonitorIconSource(path: nil, bundleID: "org.example.App", pid: 42)
        XCTAssertFalse(source.matches(executable: nil, identifier: "org.example.Other"))
    }

    func testLocalFinderIconIsCachedByPath() async {
        let store = MonitorIconStore()
        let source = MonitorIconSource(path: "/System/Library/CoreServices/Finder.app", bundleID: nil, pid: nil)
        let first = await store.image(for: source)
        let second = await store.image(for: source)
        XCTAssertNotNil(first)
        XCTAssertTrue(first === second)
    }

    func testMissingBundleAndInvalidPIDLeaveFallbackVisible() async {
        let source = MonitorIconSource(path: "/missing/NoSuchApp.app", bundleID: "local.missing", pid: .max)
        let image = await MonitorIconStore().image(for: source)
        XCTAssertNil(image)
    }
}
