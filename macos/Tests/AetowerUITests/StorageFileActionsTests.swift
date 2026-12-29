import Foundation
import XCTest
@testable import AetowerUI

final class StorageFileActionsTests: XCTestCase {
    private enum LaunchError: Error {
        case denied
    }

    func testCompareSkipsIncompletePairs() throws {
        let actions = StorageFileActions(launch: { _, _ in XCTFail("No pair to launch") })
        for paths in [[], ["/one"]] {
            try actions.compare(paths) { _ in XCTFail("No pair to copy") }
        }
    }

    func testComparePassesOnlyFirstPairAsSeparateArguments() throws {
        var invocations = 0
        let actions = StorageFileActions(launch: { executable, arguments in
            invocations += 1
            XCTAssertEqual(executable.path, "/usr/bin/opendiff")
            XCTAssertEqual(arguments, [NSHomeDirectory() + "/one 'file'", "/two; $(literal)"])
        })

        try actions.compare(["~/one 'file'", "/two; $(literal)", "/unused"]) { _ in
            XCTFail("A successful launch should not copy a command")
        }
        XCTAssertEqual(invocations, 1)
    }

    func testCompareCopiesExpandedPairAndPropagatesLaunchError() {
        let actions = StorageFileActions(launch: { _, _ in throw LaunchError.denied })
        var copied: [String] = []
        XCTAssertThrowsError(try actions.compare(["/a", "~/b", "/c"]) { copied = $0 }) { error in
            XCTAssertEqual(error as? LaunchError, .denied)
        }
        XCTAssertEqual(copied, ["/a", NSHomeDirectory() + "/b"])
    }

    func testQuickLookChecksExpandedPathAndRequestsPreview() throws {
        let expected = NSHomeDirectory() + "/images/a b.png"
        var checked: [String] = []
        var arguments: [String] = []
        let actions = StorageFileActions(fileExists: {
            checked.append($0)
            return true
        }, launch: { executable, argv in
            XCTAssertEqual(executable.path, "/usr/bin/qlmanage")
            arguments = argv
        })

        try actions.quickLook(path: "~/images/a b.png") { _ in XCTFail("File exists") }
        XCTAssertEqual(checked, [expected])
        XCTAssertEqual(arguments, ["-p", expected])
    }

    func testQuickLookRevealsMissingFileWithoutLaunching() throws {
        let actions = StorageFileActions(fileExists: { _ in false }, launch: { _, _ in
            XCTFail("A missing file should go to Finder")
        })
        var revealed: [String] = []
        try actions.quickLook(path: "~/missing") { revealed.append($0) }
        XCTAssertEqual(revealed, [NSHomeDirectory() + "/missing"])
    }

    func testQuickLookPropagatesLaunchErrorForExistingFile() {
        let actions = StorageFileActions(fileExists: { _ in true }, launch: { _, _ in
            throw LaunchError.denied
        })
        XCTAssertThrowsError(try actions.quickLook(path: "/file") { _ in XCTFail("File exists") }) { error in
            XCTAssertEqual(error as? LaunchError, .denied)
        }
    }
}
