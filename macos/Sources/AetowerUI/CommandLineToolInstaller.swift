import Foundation
import Observation

/// Shared by the setup checklist and the AI Clients card. The bundled CLI
/// owns all link changes and verifies ownership again at the time of use.
@MainActor
@Observable
final class CommandLineToolInstaller {
    static let linkPath = "/usr/local/bin/aetower"
    private static let queue = BridgeReadQueue("command-line-tool")

    enum Action: String, Sendable {
        case install
        case uninstall
    }

    enum State: Equatable, Sendable {
        case checking
        case installed
        case notInstalled
        case conflict
        case unavailable
    }

    typealias Capture = @Sendable (String, [String], TimeInterval, Int) throws -> CommandCapture.Output

    private let tool: Tool
    private let task: AppStateTask
    private(set) var state = State.checking
    private(set) var message: String?
    private(set) var isError = false
    private(set) var isBusy = false

    convenience init() {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/aetower", isDirectory: false)
        self.init(helper: helper.path, link: Self.linkPath, capture: CommandCapture.run)
    }

    init(helper: String, link: String, task: AppStateTask = AppStateTask(), capture: @escaping Capture) {
        self.tool = Tool(helper: helper, link: link, capture: capture)
        self.task = task
    }

    func refresh() {
        start(nil)
    }

    func perform(_ action: Action) {
        guard state == .installed || (state == .notInstalled && action == .install) else { return }
        start(action)
    }

    func stop() {
        task.cancel()
        state = .checking
        isBusy = false
        message = nil
        isError = false
    }

    private func start(_ action: Action?) {
        guard !isBusy else { return }
        isBusy = true
        message = nil
        task.fetch(owner: self, operation: { [tool, worker = Self.queue] in
            await worker.read { tool.run(action) }
        }) { owner, result in
            owner.isBusy = false
            guard case .success(let response?) = result else { return }
            owner.state = response.state
            owner.message = response.message
            owner.isError = response.isError
        }
    }

    private struct Response: Sendable {
        let state: State
        let message: String?
        let isError: Bool
    }

    private struct Tool: Sendable {
        let helper: String
        let link: String
        let capture: Capture

        func run(_ action: Action?) -> Response {
            let state = inspect()
            switch state {
            case .unavailable:
                return Response(state: state, message: "The bundled aetower CLI wasn't found in this app.", isError: true)
            case .conflict:
                let message = "\(link) already exists and does not point directly to this app's CLI. It was left untouched."
                return Response(state: state, message: message, isError: true)
            default:
                break
            }
            guard let action else { return Response(state: state, message: nil, isError: false) }
            do {
                let output = try capture(helper, [action.rawValue], 10, 16 * 1024)
                let failed = output.exitCode != 0
                let data = failed ? output.stderr : output.stdout
                let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let message = failed && text.isEmpty ? "The CLI exited with status \(output.exitCode)." : text
                return Response(state: inspect(), message: message, isError: failed)
            } catch {
                return Response(state: inspect(), message: error.localizedDescription, isError: true)
            }
        }

        private func inspect() -> State {
            let files = FileManager.default
            guard fileType(helper) == .typeRegular, files.isReadableFile(atPath: helper),
                  files.isExecutableFile(atPath: helper) else {
                return .unavailable
            }
            guard let type = fileType(link) else { return .notInstalled }
            guard type == .typeSymbolicLink,
                  let destination = try? files.destinationOfSymbolicLink(atPath: link) else {
                return .conflict
            }
            // Relative targets resolve from the link's parent. A second link
            // in the final component is never owned, even if it ends here.
            let parent = (link as NSString).deletingLastPathComponent
            let target = destination.hasPrefix("/") ? destination : parent + "/" + destination
            guard fileType(target) == .typeRegular else { return .conflict }
            let actual = (target as NSString).resolvingSymlinksInPath
            let expected = (helper as NSString).resolvingSymlinksInPath
            return actual.utf8.elementsEqual(expected.utf8) ? .installed : .conflict
        }

        private func fileType(_ path: String) -> FileAttributeType? {
            (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
        }
    }
}
