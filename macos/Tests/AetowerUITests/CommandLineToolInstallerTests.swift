import Dispatch
import Foundation
import Synchronization
import Testing
@testable import AetowerUI

@MainActor
@Suite(.serialized)
struct CommandLineToolInstallerTests {
    private typealias Installer = CommandLineToolInstaller

    /// Only the injected fake manipulates links in this private directory.
    private struct Fixture: Sendable {
        let directory: URL
        let helper: String
        let link: String

        init() throws {
            let files = FileManager.default
            directory = files.temporaryDirectory.appendingPathComponent("CLI test \(UUID())")
            helper = directory.appendingPathComponent("My App.app/Contents/Helpers/aetower").path
            link = directory.appendingPathComponent("bin/aetower").path
            for path in [helper, link] {
                try files.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                          withIntermediateDirectories: true)
            }
            try Data("inert fixture".utf8).write(to: URL(fileURLWithPath: helper))
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper)
        }

        func remove() {
            try? FileManager.default.removeItem(at: directory)
        }

        func point(to destination: String) throws {
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: destination)
        }
    }

    @Test
    func delegatesOnlyExplicitVerbsAndRefreshesStatus() async throws {
        let files = try Fixture()
        defer { files.remove() }
        let calls = Mutex<[String]>([])
        let task = AppStateTask()
        let installer = Installer(helper: files.helper, link: files.link, task: task) { executable, args, timeout, cap in
            dispatchPrecondition(condition: .notOnQueue(.main))
            #expect(executable == files.helper)
            #expect(timeout > 0 && timeout <= 10)
            #expect(cap > 0 && cap <= 16 * 1024)
            calls.withLock { $0.append(contentsOf: args) }
            switch args {
            case ["install"]: try files.point(to: files.helper)
            case ["uninstall"]: try FileManager.default.removeItem(atPath: files.link)
            default: Issue.record("Unexpected command")
            }
            return .init(exitCode: 0, stdout: Data("completed\n".utf8), stderr: Data())
        }
        installer.refresh()
        await task.current?.value
        #expect(installer.state == .notInstalled)
        installer.perform(.install)
        #expect(installer.isBusy)
        let first = try #require(task.current)
        installer.perform(.install)
        installer.refresh()
        #expect(task.current == first)
        await first.value
        #expect(installer.state == .installed)
        #expect(installer.message == "completed")
        #expect(!installer.isError)
        installer.perform(.uninstall)
        await task.current?.value
        #expect(installer.state == .notInstalled)
        #expect(calls.withLock { $0 } == ["install", "uninstall"])
    }

    @Test
    func recognizesOnlyDirectLinksAndNeverChangesConflicts() async throws {
        let files = try Fixture()
        defer { files.remove() }
        let manager = FileManager.default
        let task = AppStateTask()
        let installer = Installer(helper: files.helper, link: files.link, task: task) { _, _, _, _ in
            Issue.record("Conflicts and missing helpers cannot trigger a command")
            throw CancellationError()
        }
        try files.point(to: "../My App.app/Contents/Helpers/aetower")
        installer.refresh()
        await task.current?.value
        #expect(installer.state == .installed)

        let alias = files.directory.appendingPathComponent("indirect").path
        let foreign = files.directory.appendingPathComponent("another CLI")
        try manager.createSymbolicLink(atPath: alias, withDestinationPath: files.helper)
        try Data("foreign".utf8).write(to: foreign)
        for destination in [alias, foreign.path, "missing"] {
            try manager.removeItem(atPath: files.link)
            try files.point(to: destination)
            // The first conflict appeared after the card reported a valid link.
            installer.perform(.uninstall)
            await task.current?.value
            installer.refresh()
            await task.current?.value
            #expect(installer.state == .conflict)
            installer.perform(.install)
            #expect(task.current == nil)
            #expect(try manager.destinationOfSymbolicLink(atPath: files.link) == destination)
        }
        try manager.removeItem(atPath: files.link)
        try manager.copyItem(atPath: foreign.path, toPath: files.link)
        installer.refresh()
        await task.current?.value
        #expect(installer.state == .conflict)
        #expect(try Data(contentsOf: URL(fileURLWithPath: files.link)) == Data("foreign".utf8))
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: files.helper)
        installer.refresh()
        await task.current?.value
        #expect(installer.state == .unavailable)
        try manager.removeItem(atPath: files.helper)
        installer.refresh()
        await task.current?.value
        #expect(installer.state == .unavailable)
        #expect(installer.isError)
    }

    @Test
    func preservesHelperFailureAndCaptureErrors() async throws {
        let files = try Fixture()
        defer { files.remove() }
        try files.point(to: files.helper)
        let task = AppStateTask()
        let installer = Installer(helper: files.helper, link: files.link, task: task) { _, args, _, _ in
            if args == ["install"] { throw CommandCapture.Failure.timedOut }
            return .init(exitCode: 4, stdout: Data("ignored".utf8), stderr: Data("aetower: permission denied\n".utf8))
        }
        installer.refresh()
        await task.current?.value
        installer.perform(.uninstall)
        await task.current?.value
        #expect(installer.isError)
        #expect(installer.message == "aetower: permission denied")
        #expect(installer.state == .installed)
        installer.perform(.install)
        await task.current?.value
        #expect(installer.message == CommandCapture.Failure.timedOut.localizedDescription)
        #expect(!installer.isBusy)
    }

    @Test
    func dismissalRejectsLateCompletionAndPermitsFreshInspection() async throws {
        let files = try Fixture()
        defer { files.remove() }
        let started = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let task = AppStateTask()
        let installer = Installer(helper: files.helper, link: files.link, task: task) { _, _, _, _ in
            started.withLock { $0 = true }
            _ = release.wait(timeout: .now() + 5)
            return .init(exitCode: 0, stdout: Data("stale success".utf8), stderr: Data())
        }
        installer.refresh()
        await task.current?.value
        installer.perform(.install)
        let old = try #require(task.current)
        let deadline = ContinuousClock.now + .seconds(2)
        while !started.withLock({ $0 }) && ContinuousClock.now < deadline { await Task.yield() }
        try #require(started.withLock { $0 })
        installer.stop()
        #expect(old.isCancelled)
        #expect(!installer.isBusy)
        installer.refresh()
        let latest = try #require(task.current)
        release.signal()
        await old.value
        await latest.value
        #expect(installer.state == .notInstalled)
        #expect(installer.message == nil)
        #expect(!installer.isBusy)
    }
}
