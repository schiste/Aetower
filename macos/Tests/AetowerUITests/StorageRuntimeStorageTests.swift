import Foundation
import XCTest
@testable import AetowerUI

private typealias RuntimeService = StorageRuntimeStorageService

private enum Command {
    static let volumes = "docker volume ls -q --filter dangling=true"
    static let containers = "docker ps -q"
    static let images = "docker image ls -q"
    static let anonymous = volumes + " --filter label=com.docker.volume.anonymous"
    static let usage = "docker system df"
    static let inspect = "docker volume inspect --format {{.Name}}\t{{.CreatedAt}} alpha beta"
    static let volumePrune = "docker volume prune --force"
    static let systemPrune = "docker system prune --all --force"
    static let trim = "sudo -n fstrim --all --verbose"
    static let required: Set<String> = [volumes, containers, images]
    static let optional: Set<String> = [anonymous, usage]

    static func result(_ output: String, status: Int32 = 0) -> RuntimeService.CommandResult {
        .init(exitCode: status, stdout: output, output: output)
    }

    static let replies = [
        volumes: result("alpha\n\nbeta\n"),
        containers: result("one\ntwo"),
        images: result("duplicate\nduplicate"),
        anonymous: result("alpha"),
        usage: result("Images 3 2 1.5GB reclaimable"),
        inspect: result("alpha\t2000-01-01T00:00:00Z\nbeta\t2099-01-01T00:00:00Z"),
        volumePrune: result("volumes"),
        systemPrune: result("system"),
        trim: result("trim"),
    ]
}

private final class RecordingCommands: @unchecked Sendable {
    private let condition = NSCondition()
    private var calls: [String] = []
    private var active = 0
    private var peak = 0
    private var missedBarrier = false
    private let replies: [String: RuntimeService.CommandResult]
    private let checkOverlap: Bool

    init(_ replies: [String: RuntimeService.CommandResult] = Command.replies, checkOverlap: Bool = false) {
        self.replies = replies
        self.checkOverlap = checkOverlap
    }

    var runner: RuntimeService.Runner { .init(isInstalled: { true }, execute: run) }
    var commands: [String] { condition.withLock { calls } }
    var maximumActive: Int { condition.withLock { peak } }
    var overlapped: Bool { condition.withLock { !missedBarrier } }

    private func run(_ arguments: [String]) -> RuntimeService.CommandResult? {
        let command = arguments.joined(separator: " ")
        condition.lock()
        defer {
            active -= 1
            condition.unlock()
        }
        calls.append(command)
        active += 1
        peak = max(active, peak)
        condition.broadcast()
        if checkOverlap, let batch = [Command.required, Command.optional].first(where: { $0.contains(command) }) {
            // Hold each read until all its peers enter. The timeout only prevents a deadlocked test.
            let deadline = Date().addingTimeInterval(3)
            while !batch.isSubset(of: calls) {
                guard condition.wait(until: deadline) else {
                    missedBarrier = true
                    break
                }
            }
        }
        return replies[command]
    }
}

@MainActor
final class StorageRuntimeStorageTests: XCTestCase {
    func testMissingColimaSkipsAllProbes() async {
        let runner = RuntimeService.Runner(isInstalled: { false }) { _ in
            XCTFail("No command should run without Lima data")
            return nil
        }
        let inventory = await RuntimeService.probe(using: runner)
        XCTAssertFalse(inventory.isAvailable)
    }

    func testReadsOverlapInBoundedGroupsBeforeInspection() async {
        let script = RecordingCommands(checkOverlap: true)
        let inventory = await RuntimeService.probe(using: script.runner)
        XCTAssertTrue(script.overlapped)
        XCTAssertEqual(script.maximumActive, 3)
        XCTAssertEqual(Set(script.commands.prefix(3)), Command.required)
        XCTAssertEqual(Set(script.commands.dropFirst(3).prefix(2)), Command.optional)
        XCTAssertEqual(Array(script.commands.dropFirst(5)), [Command.inspect])
        XCTAssertTrue(inventory.isAvailable)
        XCTAssertEqual(inventory.activeContainerCount, 2)
        XCTAssertEqual(inventory.totalImageCount, 1)
        XCTAssertEqual(inventory.danglingVolumeCount, 2)
        XCTAssertEqual(inventory.anonymousDanglingVolumeCount, 1)
        XCTAssertEqual(inventory.staleDanglingVolumeCount, 1)
        XCTAssertEqual(inventory.safeReclaimableBytes, 1_500_000_000)
    }

    func testMissingRequiredReadSkipsOptionalWork() async {
        for missing in Command.required {
            var replies = Command.replies
            replies[missing] = nil
            let script = RecordingCommands(replies)
            let inventory = await RuntimeService.probe(using: script.runner)
            XCTAssertFalse(inventory.isAvailable)
            XCTAssertEqual(Set(script.commands), Command.required)
        }
    }

    func testOptionalFailuresPreserveCountsAndEmptyListsSkipInspection() async {
        var replies = Command.replies
        replies[Command.anonymous] = nil
        replies[Command.usage] = nil
        replies[Command.inspect] = Command.result("alpha\t2000-01-01T00:00:00Z", status: 1)
        let inventory = await RuntimeService.probe(using: RecordingCommands(replies).runner)
        XCTAssertTrue(inventory.isAvailable)
        XCTAssertEqual(inventory.danglingVolumeCount, 2)
        XCTAssertEqual(inventory.anonymousDanglingVolumeCount, 0)
        XCTAssertNil(inventory.oldestDanglingVolumeAgeDays)
        XCTAssertNil(inventory.aggressiveReclaimableBytes)

        replies[Command.volumes] = Command.result(" \n")
        let empty = RecordingCommands(replies)
        let noVolumes = await RuntimeService.probe(using: empty.runner)
        XCTAssertEqual(noVolumes.danglingVolumeCount, 0)
        XCTAssertEqual(empty.commands.count, 5)
    }

    func testCleanupVerifiesAfterOrderedWrites() async {
        let script = RecordingCommands()
        let result = await RuntimeService.clean(scope: .aggressive, using: script.runner)
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(Array(script.commands.prefix(4)), [
            Command.usage, Command.volumePrune, Command.systemPrune, Command.trim,
        ])
        XCTAssertEqual(script.commands.last, Command.inspect)
        XCTAssertEqual(result.estimatedBytes, 1_500_000_000)
        XCTAssertEqual(result.postCleanupInventory?.danglingVolumeCount, 2)
    }

    func testSafeCleanupTimeoutSkipsTrimAndVerification() async {
        var replies = Command.replies
        replies[Command.systemPrune] = nil
        let script = RecordingCommands(replies)
        let result = await RuntimeService.clean(scope: .safe, using: script.runner)
        XCTAssertFalse(result.succeeded)
        XCTAssertNil(result.postCleanupInventory)
        XCTAssertEqual(script.commands, [Command.usage, Command.systemPrune])
    }
}
