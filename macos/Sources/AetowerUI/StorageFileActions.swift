import Foundation

struct StorageFileActions {
    private let fileExists: (String) -> Bool
    private let launch: (URL, [String]) throws -> Void

    init(
        fileExists: @escaping (String) -> Bool = FileManager.default.fileExists(atPath:),
        launch: @escaping (URL, [String]) throws -> Void = StorageFileActions.run
    ) {
        self.fileExists = fileExists
        self.launch = launch
    }

    func compare(_ paths: [String], copyDiff: ([String]) -> Void) throws {
        guard paths.count >= 2 else { return }
        let pair = paths.prefix(2).map { NSString(string: $0).expandingTildeInPath }
        do {
            try launch(URL(fileURLWithPath: "/usr/bin/opendiff"), pair)
        } catch {
            copyDiff(pair)
            throw error
        }
    }

    func quickLook(path: String, reveal: (String) -> Void) throws {
        let expanded = NSString(string: path).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        guard fileExists(url.path) else {
            reveal(expanded)
            return
        }
        try launch(URL(fileURLWithPath: "/usr/bin/qlmanage"), ["-p", url.path])
    }

    private static func run(executable: URL, arguments: [String]) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}
