import Foundation

/// Runtime-owned storage cannot be represented as a filesystem path. Docker
/// owns the metadata and must be asked before any cleanup is attempted.
struct StorageRuntimeInventory: Equatable, Sendable {
    enum Availability: Equatable, Sendable {
        case unavailable(String)
        case available
    }

    let capturedAt: Date
    let availability: Availability
    let activeContainerCount: Int
    let totalImageCount: Int
    let danglingVolumeCount: Int
    let anonymousDanglingVolumeCount: Int
    let staleDanglingVolumeCount: Int
    let oldestDanglingVolumeAgeDays: Int?
    let safeReclaimableBytes: UInt64?
    let aggressiveReclaimableBytes: UInt64?
    let detail: String

    var isAvailable: Bool {
        if case .available = availability {
            return true
        }
        return false
    }
}

struct StorageRuntimeCleanupResult: Sendable {
    let succeeded: Bool
    let output: String
    let estimatedBytes: UInt64?
    let duration: TimeInterval
    let postCleanupInventory: StorageRuntimeInventory?
}

enum StorageRuntimeCleanupScope: Sendable {
    case safe
    case aggressive
}

enum StorageRuntimeStorageService {
    private static let limaHome = NSHomeDirectory() + "/.colima/_lima"
    private static let commandTimeout: TimeInterval = 8
    private static let live = Runner(
        isInstalled: { FileManager.default.fileExists(atPath: limaHome) },
        execute: runColima
    )

    static func probe() async -> StorageRuntimeInventory {
        await probe(using: live)
    }

    static func clean(scope: StorageRuntimeCleanupScope) async -> StorageRuntimeCleanupResult {
        await clean(scope: scope, using: live)
    }

    static func probe(using runner: Runner) async -> StorageRuntimeInventory {
        let capturedAt = Date()
        guard runner.isInstalled() else {
            return unavailable(capturedAt, "Colima is not installed or has no Lima data directory.")
        }

        // Join the three required reads before spending time on optional details.
        async let volumeRead = runner.docker(["volume", "ls", "-q", "--filter", "dangling=true"])
        async let containerRead = runner.docker(["ps", "-q"])
        async let imageRead = runner.docker(["image", "ls", "-q"])
        guard case let (counts?, containers?, images?) = await (volumeRead, containerRead, imageRead)
        else {
            return unavailable(capturedAt, "Docker/Colima did not answer within the storage probe timeout.")
        }

        let danglingNames = nonEmptyLines(counts.stdout)
        async let anonymousRead = runner.docker([
            "volume", "ls", "-q", "--filter", "dangling=true",
            "--filter", "label=com.docker.volume.anonymous",
        ])
        async let usageRead = runner.docker(["system", "df"])
        let (anonymousResult, usage) = await (anonymousRead, usageRead)
        let anonymous = anonymousResult.map { nonEmptyLines($0.stdout).count } ?? 0
        let estimates = parseReclaimableBytes(usage?.stdout)
        let aging = await inspectDanglingVolumes(names: danglingNames, using: runner)
        return StorageRuntimeInventory(
            capturedAt: capturedAt,
            availability: .available,
            activeContainerCount: nonEmptyLines(containers.stdout).count,
            totalImageCount: Set(nonEmptyLines(images.stdout)).count,
            danglingVolumeCount: danglingNames.count,
            anonymousDanglingVolumeCount: anonymous,
            staleDanglingVolumeCount: aging.staleCount,
            oldestDanglingVolumeAgeDays: aging.oldestAgeDays,
            safeReclaimableBytes: estimates.safe,
            aggressiveReclaimableBytes: estimates.aggressive,
            detail: "Runtime inventory is live; filesystem indexing is not used for Docker-owned data."
        )
    }

    static func clean(scope: StorageRuntimeCleanupScope, using runner: Runner) async -> StorageRuntimeCleanupResult {
        let started = Date()
        var outputs: [String] = []
        var succeeded = true
        var estimated: UInt64?

        if let before = await runner.docker(["system", "df"])?.stdout {
            let parsed = parseReclaimableBytes(before)
            estimated = switch scope {
            case .safe: parsed.safe
            case .aggressive: parsed.aggressive
            }
        }

        if case .aggressive = scope {
            guard let result = await runner.docker(["volume", "prune", "--force"]) else {
                return StorageRuntimeCleanupResult(succeeded: false, output: "Docker volume prune timed out.", estimatedBytes: estimated, duration: Date().timeIntervalSince(started), postCleanupInventory: nil)
            }
            outputs.append(result.output)
            succeeded = succeeded && result.exitCode == 0
        }

        guard let result = await runner.docker(["system", "prune", "--all", "--force"]) else {
            return StorageRuntimeCleanupResult(succeeded: false, output: outputs.joined(separator: "\n"), estimatedBytes: estimated, duration: Date().timeIntervalSince(started), postCleanupInventory: nil)
        }
        outputs.append(result.output)
        succeeded = succeeded && result.exitCode == 0

        // TRIM is best-effort: Docker deletion is still a valid success, but
        // the UI must distinguish logical deletion from host free-space gain.
        if let trim = await runner.colima(["sudo", "-n", "fstrim", "--all", "--verbose"]) {
            outputs.append(trim.output)
        }
        let postCleanupInventory = await probe(using: runner)
        outputs.append("Verified remaining dangling volumes: \(postCleanupInventory.danglingVolumeCount).")
        return StorageRuntimeCleanupResult(
            succeeded: succeeded,
            output: outputs.joined(separator: "\n"),
            estimatedBytes: estimated,
            duration: Date().timeIntervalSince(started),
            postCleanupInventory: postCleanupInventory
        )
    }

    private static func unavailable(_ date: Date, _ detail: String) -> StorageRuntimeInventory {
        StorageRuntimeInventory(
            capturedAt: date,
            availability: .unavailable(detail),
            activeContainerCount: 0,
            totalImageCount: 0,
            danglingVolumeCount: 0,
            anonymousDanglingVolumeCount: 0,
            staleDanglingVolumeCount: 0,
            oldestDanglingVolumeAgeDays: nil,
            safeReclaimableBytes: nil,
            aggressiveReclaimableBytes: nil,
            detail: detail
        )
    }

    struct CommandResult: Sendable {
        let exitCode: Int32
        let stdout: String
        let output: String
    }

    struct Runner: Sendable {
        let isInstalled: @Sendable () -> Bool
        let execute: @Sendable ([String]) -> CommandResult?

        func docker(_ arguments: [String]) async -> CommandResult? {
            await colima(["docker"] + arguments)
        }

        func colima(_ arguments: [String]) async -> CommandResult? {
            // CommandCapture polls synchronously. Keep it off Swift's cooperative executor.
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: execute(arguments))
                }
            }
        }
    }

    private static func runColima(arguments: [String]) -> CommandResult? {
        guard let result = try? CommandCapture.run(
            executable: "/usr/bin/env",
            arguments: ["LIMA_HOME=\(limaHome)", "limactl", "shell", "colima"] + arguments,
            timeout: commandTimeout
        ) else { return nil }

        let out = String(decoding: result.stdout, as: UTF8.self)
        let err = String(decoding: result.stderr, as: UTF8.self)
        return CommandResult(
            exitCode: result.exitCode,
            stdout: out,
            output: [out, err].filter { !$0.isEmpty }.joined(separator: "\n")
        )
    }

    private static func nonEmptyLines(_ value: String) -> [String] {
        value.split(whereSeparator: { $0.isNewline }).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func inspectDanglingVolumes(
        names: [String], using runner: Runner
    ) async -> (staleCount: Int, oldestAgeDays: Int?) {
        guard !names.isEmpty,
              let result = await runner.docker(["volume", "inspect", "--format", "{{.Name}}\t{{.CreatedAt}}"] + names),
              result.exitCode == 0
        else { return (0, nil) }
        let now = Date()
        let dates = nonEmptyLines(result.stdout).compactMap { line -> Date? in
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            return parseDockerDate(parts[1])
        }
        let ages = dates.map { max(0, Int(now.timeIntervalSince($0) / 86400)) }
        return (ages.filter { $0 >= 90 }.count, ages.max())
    }

    private static func parseDockerDate(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) {
            return date
        }
        let fallback = DateFormatter()
        fallback.locale = Locale(identifier: "en_US_POSIX")
        fallback.timeZone = TimeZone(secondsFromGMT: 0)
        fallback.dateFormat = "yyyy-MM-dd HH:mm:ss ZZZ"
        return fallback.date(from: value)
    }

    private static func parseReclaimableBytes(_ value: String?) -> (safe: UInt64?, aggressive: UInt64?) {
        guard let value else { return (nil, nil) }
        let values = value.split(whereSeparator: { $0.isNewline }).compactMap { line -> UInt64? in
            guard line.contains("reclaimable") || line.contains("(0%)") else { return nil }
            let tokens = line.split(whereSeparator: { $0.isWhitespace })
            guard let token = tokens.dropFirst(3).first(where: { $0.contains("B") }) else { return nil }
            return parseByteToken(String(token))
        }
        let total = values.reduce(UInt64(0), &+)
        return (total > 0 ? total : nil, total > 0 ? total : nil)
    }

    private static func parseByteToken(_ token: String) -> UInt64? {
        let normalized = token.replacingOccurrences(of: ",", with: "").uppercased()
        let suffixes: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("KB", 1e3), ("B", 1)]
        for (suffix, multiplier) in suffixes where normalized.hasSuffix(suffix) {
            guard let number = Double(normalized.dropLast(suffix.count)) else { return nil }
            return UInt64(number * multiplier)
        }
        return nil
    }
}
