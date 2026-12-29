import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Synchronous capture for noninteractive tools. A single poll loop owns the
/// two readers, so an inherited writer cannot strand a reader task at EOF.
enum CommandCapture {
    struct Output {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
    }

    enum Failure: LocalizedError {
        case timedOut
        case outputLimit

        var errorDescription: String? {
            switch self {
            case .timedOut: "Command timed out."
            case .outputLimit: "Command output exceeded the capture limit."
            }
        }
    }

    static func run(
        executable: String,
        arguments: [String],
        timeout: TimeInterval,
        streamLimit: Int = 16 * 1024 * 1024
    ) throws -> Output {
        try Task.checkCancellation()
        guard timeout.isFinite, timeout > 0 else { throw Failure.timedOut }
        guard !executable.utf8.contains(0), !arguments.contains(where: { $0.utf8.contains(0) }) else {
            throw systemError(EINVAL)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let out = Pipe()
        let err = Pipe()
        defer {
            for pipe in [out, err] {
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
            }
        }

        var streams = try [out, err].map { pipe in
            let reader = pipe.fileHandleForReading.fileDescriptor
            let writer = pipe.fileHandleForWriting.fileDescriptor
            let flags = fcntl(reader, F_GETFL)
            guard flags >= 0, fcntl(reader, F_SETFL, flags | O_NONBLOCK) >= 0,
                  fcntl(reader, F_SETFD, FD_CLOEXEC) >= 0,
                  fcntl(writer, F_SETFD, FD_CLOEXEC) >= 0 else { throw systemError(errno) }
            return pollfd(fd: reader, events: Int16(POLLIN), revents: 0)
        }
        let pid = try launch(executable, arguments, out, err)
        var reaped = false
        defer { if !reaped { terminateAndReap(pid) } }
        try out.fileHandleForWriting.close()
        try err.fileHandleForWriting.close()

        var data = [Data(), Data()]
        var chunk = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            try Task.checkCancellation()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw Failure.timedOut }
            // Keep the leader waitable until both EOFs. This reserves its PID
            // if descendants hold a writer and we need to signal the group.
            if streams.allSatisfy({ $0.fd < 0 }) {
                var status: Int32 = 0
                let child = waitpid(pid, &status, WNOHANG)
                if child == pid {
                    reaped = true
                    // Foundation uses the terminating signal for abnormal exits.
                    let signal = status & 0x7f
                    let code = signal == 0 ? (status >> 8) & 0xff : signal
                    return Output(exitCode: code, stdout: data[0], stderr: data[1])
                }
                if child < 0 && errno != EINTR {
                    reaped = errno == ECHILD
                    throw systemError(errno)
                }
            }
            let waitMillis = Int32(min(20, remaining * 1_000).rounded(.up))
            let ready = poll(&streams, 2, waitMillis)
            if ready < 0 {
                if errno == EINTR { continue }
                throw systemError(errno)
            }
            for index in streams.indices where streams[index].revents != 0 {
                let count = read(streams[index].fd, &chunk, chunk.count)
                if count < 0 {
                    if errno == EAGAIN || errno == EINTR { continue }
                    throw systemError(errno)
                }
                if count == 0 {
                    streams[index].fd = -1
                    continue
                }
                guard streamLimit >= data[index].count,
                      count <= streamLimit - data[index].count else { throw Failure.outputLimit }
                data[index].append(contentsOf: chunk.prefix(count))
            }
        }
    }

    private static func launch(
        _ executable: String, _ arguments: [String], _ out: Pipe, _ err: Pipe
    ) throws -> pid_t {
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        let flags = Int16(POSIX_SPAWN_SETPGROUP) | Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
        #else
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        let flags = Int16(POSIX_SPAWN_SETPGROUP)
        #endif
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setflags(&attributes, flags))
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_adddup2(&actions, out.fileHandleForWriting.fileDescriptor, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, err.fileHandleForWriting.fileDescriptor, STDERR_FILENO))

        let environment = RuntimeConfiguration.subprocessEnvironment.map { "\($0.key)=\($0.value)" }
        var argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) }
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0) }
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        guard !argv.contains(nil), !envp.contains(nil) else { throw systemError(ENOMEM) }
        argv.append(nil)
        envp.append(nil)
        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable, &actions, &attributes, &argv, &envp))
        return pid
    }

    private static func terminateAndReap(_ pid: pid_t) {
        if kill(-pid, SIGTERM) == 0 {
            // Give command-line tools a brief chance to finish their own cleanup.
            _ = poll(nil, 0, 250)
        }
        if kill(-pid, SIGKILL) < 0 {
            _ = kill(pid, SIGKILL)
        }
        while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
    }

    private static func check(_ code: Int32) throws {
        if code != 0 { throw systemError(code) }
    }

    private static func systemError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
