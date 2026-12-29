import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import AetowerUI

final class CommandCaptureTests: XCTestCase {
    func testCommandDiscoveryUsesConfiguredSearchPath() throws {
        let result = try CommandCapture.run(
            executable: "/usr/bin/env",
            arguments: ["sh", "-c", #"test -n "$PATH" && command -v sh >/dev/null"#],
            timeout: 5
        )
        XCTAssertEqual(result.exitCode, 0)
    }

    func testBothStreamsExceedPipeCapacityAndStdinGetsEOF() throws {
        let result = try CommandCapture.run(
            executable: "/bin/sh",
            arguments: ["-c", """
            if read value; then exit 90; fi
            head -c 524288 /dev/zero >&2
            head -c 524288 /dev/zero
            exit 7
            """],
            timeout: 5,
            streamLimit: 524_288
        )
        XCTAssertEqual(result.exitCode, 7)
        XCTAssertEqual(result.stdout, Data(count: 524_288))
        XCTAssertEqual(result.stderr, Data(count: 524_288))
    }

    func testSeparateStreamsPreserveWhitespaceAndArgumentBoundaries() throws {
        let result = try CommandCapture.run(
            executable: "/bin/sh",
            arguments: ["-c", #"printf '%s' "$1"; printf ' warning\n' >&2"#, "test", "x ; y"],
            timeout: 5
        )
        XCTAssertEqual(result.stdout, Data("x ; y".utf8))
        XCTAssertEqual(result.stderr, Data(" warning\n".utf8))
    }

    func testRejectsExcessOnEitherStream() {
        for script in ["printf 12345", "printf 12345 >&2"] {
            XCTAssertThrowsError(try CommandCapture.run(
                executable: "/bin/sh", arguments: ["-c", script], timeout: 5, streamLimit: 4
            )) { error in
                guard case CommandCapture.Failure.outputLimit = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
        }
    }

    func testDeadlineReapsUncooperativeChildAndHandlesInheritedWriters() throws {
        for script in ["trap '' TERM; exec sleep 10", "sleep 10 & exit 0"] {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let start = ProcessInfo.processInfo.systemUptime
            XCTAssertThrowsError(try CommandCapture.run(
                executable: "/bin/sh",
                arguments: ["-c", #"echo $$ > "$1"; "# + script, "test", file.path],
                timeout: 0.25
            )) { error in
                guard case CommandCapture.Failure.timedOut = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 3)
            let pid = try XCTUnwrap(Int32(String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .newlines)))
            let waited = waitpid(pid, nil, WNOHANG)
            let failure = errno
            XCTAssertEqual(waited, -1)
            XCTAssertEqual(failure, ECHILD)
        }
    }

    func testLaunchFailureDoesNotPreventNextCapture() throws {
        XCTAssertThrowsError(try CommandCapture.run(executable: "/missing-command", arguments: [], timeout: 1))
        let result = try CommandCapture.run(executable: "/bin/sh", arguments: ["-c", "exit 0"], timeout: 5)
        XCTAssertEqual(result.exitCode, 0)
    }
}
