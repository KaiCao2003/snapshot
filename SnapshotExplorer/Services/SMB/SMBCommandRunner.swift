import Darwin
import Foundation

/// The complete executable allow-list used by the SMB infrastructure.
public enum SMBSystemExecutable: String, Codable, Sendable {
    case smbutil = "/usr/bin/smbutil"
    case mount = "/sbin/mount"
    case unmount = "/sbin/umount"
}

public struct SMBCommandResult: Equatable, Sendable {
    public let executable: SMBSystemExecutable
    public let arguments: [String]
    public let exitStatus: Int32
    public let terminationSignal: Int32?
    public let standardOutput: Data
    public let standardError: Data

    public init(
        executable: SMBSystemExecutable,
        arguments: [String],
        exitStatus: Int32,
        terminationSignal: Int32? = nil,
        standardOutput: Data = Data(),
        standardError: Data = Data()
    ) {
        self.executable = executable
        self.arguments = arguments
        self.exitStatus = exitStatus
        self.terminationSignal = terminationSignal
        self.standardOutput = standardOutput
        self.standardError = standardError
    }

    public var succeeded: Bool { exitStatus == 0 && terminationSignal == nil }
    public var standardOutputString: String {
        String(decoding: standardOutput, as: UTF8.self)
    }
    public var standardErrorString: String {
        String(decoding: standardError, as: UTF8.self)
    }
}

public protocol SMBCommandRunning: Sendable {
    func run(
        _ executable: SMBSystemExecutable,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> SMBCommandResult
}

/// Runs only allow-listed Apple executables, without a shell.
///
/// `posix_spawn` receives a separately allocated argv element for every
/// argument, so spaces and shell metacharacters remain ordinary data.
public struct POSIXCommandRunner: SMBCommandRunning, Sendable {
    public let maximumOutputBytes: Int

    public init(maximumOutputBytes: Int = 8 * 1_024 * 1_024) {
        self.maximumOutputBytes = max(64 * 1_024, maximumOutputBytes)
    }

    public func run(
        _ executable: SMBSystemExecutable,
        arguments: [String],
        timeout: TimeInterval = 30
    ) async throws -> SMBCommandResult {
        guard timeout.isFinite, timeout > 0 else {
            throw SMBCommandRunnerError.invalidTimeout
        }
        try Self.validate(arguments: arguments)
        guard access(executable.rawValue, X_OK) == 0 else {
            throw SMBCommandRunnerError.executableUnavailable(executable.rawValue)
        }

        let maximumOutputBytes = maximumOutputBytes
        let cancellation = SMBCancellationFlag()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await Task.detached(priority: .utility) {
                try Self.runSynchronously(
                    executable,
                    arguments: arguments,
                    timeout: timeout,
                    maximumOutputBytes: maximumOutputBytes,
                    cancellation: cancellation
                )
            }.value
        } onCancel: {
            cancellation.cancel()
        }
    }

    private static func validate(arguments: [String]) throws {
        guard arguments.count <= 256 else {
            throw SMBCommandRunnerError.tooManyArguments
        }
        for argument in arguments {
            guard argument.utf8.count <= 16_384 else {
                throw SMBCommandRunnerError.argumentTooLong
            }
            guard !argument.unicodeScalars.contains(where: { $0.value == 0 }) else {
                throw SMBCommandRunnerError.nulInArgument
            }
        }
    }

    private static func runSynchronously(
        _ executable: SMBSystemExecutable,
        arguments: [String],
        timeout: TimeInterval,
        maximumOutputBytes: Int,
        cancellation: SMBCancellationFlag
    ) throws -> SMBCommandResult {
        var stdoutPipe = [Int32](repeating: -1, count: 2)
        var stderrPipe = [Int32](repeating: -1, count: 2)
        guard stdoutPipe.withUnsafeMutableBufferPointer({ Darwin.pipe($0.baseAddress!) }) == 0 else {
            throw SMBCommandRunnerError.systemCall("pipe", errno)
        }
        guard stderrPipe.withUnsafeMutableBufferPointer({ Darwin.pipe($0.baseAddress!) }) == 0 else {
            close(stdoutPipe[0]); close(stdoutPipe[1])
            throw SMBCommandRunnerError.systemCall("pipe", errno)
        }

        var actions: posix_spawn_file_actions_t? = nil
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            stdoutPipe.forEach { close($0) }
            stderrPipe.forEach { close($0) }
            throw SMBCommandRunnerError.systemCall("posix_spawn_file_actions_init", errno)
        }
        defer { posix_spawn_file_actions_destroy(&actions) }

        posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&actions, stdoutPipe[0])
        posix_spawn_file_actions_addclose(&actions, stderrPipe[0])
        posix_spawn_file_actions_addclose(&actions, stdoutPipe[1])
        posix_spawn_file_actions_addclose(&actions, stderrPipe[1])
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)

        var attributes: posix_spawnattr_t? = nil
        guard posix_spawnattr_init(&attributes) == 0 else {
            stdoutPipe.forEach { close($0) }
            stderrPipe.forEach { close($0) }
            throw SMBCommandRunnerError.systemCall("posix_spawnattr_init", errno)
        }
        defer { posix_spawnattr_destroy(&attributes) }
        let attributeResult = posix_spawnattr_setpgroup(&attributes, 0)
        // Inherit only the three streams installed by the file actions above.
        // Another concurrent SMB command's pipe writer would otherwise delay EOF.
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        let flagResult = posix_spawnattr_setflags(&attributes, flags)
        guard attributeResult == 0, flagResult == 0 else {
            stdoutPipe.forEach { close($0) }
            stderrPipe.forEach { close($0) }
            throw SMBCommandRunnerError.systemCall(
                "posix_spawnattr_setpgroup",
                attributeResult == 0 ? flagResult : attributeResult
            )
        }

        let strings = [executable.rawValue] + arguments
        var cStrings: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        guard !cStrings.contains(where: { $0 == nil }) else {
            cStrings.compactMap { $0 }.forEach { free($0) }
            stdoutPipe.forEach { close($0) }
            stderrPipe.forEach { close($0) }
            throw SMBCommandRunnerError.outOfMemory
        }
        defer { cStrings.compactMap { $0 }.forEach { free($0) } }
        cStrings.append(nil)

        var environmentStrings = [
            "HOME=\(FileManager.default.homeDirectoryForCurrentUser.path)",
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG=C",
            "LC_ALL=C"
        ]
        let inheritedEnvironment = ProcessInfo.processInfo.environment
        for key in ["TMPDIR", "KRB5CCNAME"] {
            guard let value = inheritedEnvironment[key],
                  !value.unicodeScalars.contains(where: { $0.value == 0 }) else { continue }
            environmentStrings.append("\(key)=\(value)")
        }
        var environment = environmentStrings.map { strdup($0) as UnsafeMutablePointer<CChar>? }
        guard !environment.contains(where: { $0 == nil }) else {
            environment.compactMap { $0 }.forEach { free($0) }
            stdoutPipe.forEach { close($0) }
            stderrPipe.forEach { close($0) }
            throw SMBCommandRunnerError.outOfMemory
        }
        defer { environment.compactMap { $0 }.forEach { free($0) } }
        environment.append(nil)

        var pid: pid_t = 0
        let spawnResult = cStrings.withUnsafeMutableBufferPointer { argv in
            environment.withUnsafeMutableBufferPointer { envp in
                posix_spawn(
                    &pid,
                    executable.rawValue,
                    &actions,
                    &attributes,
                    argv.baseAddress!,
                    envp.baseAddress!
                )
            }
        }
        close(stdoutPipe[1])
        close(stderrPipe[1])
        guard spawnResult == 0 else {
            close(stdoutPipe[0]); close(stderrPipe[0])
            throw SMBCommandRunnerError.systemCall("posix_spawn", spawnResult)
        }

        Self.makeNonBlocking(stdoutPipe[0])
        Self.makeNonBlocking(stderrPipe[0])

        var stdout = Data()
        var stderr = Data()
        var stdoutOpen = true
        var stderrOpen = true
        var childStatus: Int32?
        let deadline = Self.monotonicTime() + timeout
        var termination: SMBForcedTermination?
        var sentHardKill = false

        defer {
            if stdoutOpen { close(stdoutPipe[0]) }
            if stderrOpen { close(stderrPipe[0]) }
            if childStatus == nil {
                kill(-pid, SIGKILL)
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
            }
        }

        while stdoutOpen || stderrOpen || childStatus == nil {
            var descriptors: [pollfd] = []
            if stdoutOpen {
                descriptors.append(pollfd(fd: stdoutPipe[0], events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0))
            }
            if stderrOpen {
                descriptors.append(pollfd(fd: stderrPipe[0], events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0))
            }
            if !descriptors.isEmpty {
                _ = descriptors.withUnsafeMutableBufferPointer {
                    Darwin.poll($0.baseAddress, nfds_t($0.count), 50)
                }
            } else {
                usleep(10_000)
            }

            if stdoutOpen {
                try Self.drain(stdoutPipe[0], into: &stdout, isOpen: &stdoutOpen,
                               remainingBytes: maximumOutputBytes - stdout.count - stderr.count)
            }
            if stderrOpen {
                try Self.drain(stderrPipe[0], into: &stderr, isOpen: &stderrOpen,
                               remainingBytes: maximumOutputBytes - stdout.count - stderr.count)
            }

            let now = Self.monotonicTime()
            if termination == nil, cancellation.isCancelled {
                termination = SMBForcedTermination(reason: .cancelled, beganAt: now)
                kill(-pid, SIGTERM)
            } else if termination == nil, stdout.count + stderr.count > maximumOutputBytes {
                termination = SMBForcedTermination(reason: .outputLimit, beganAt: now)
                kill(-pid, SIGTERM)
            } else if termination == nil,
                      now >= deadline,
                      stdoutOpen || stderrOpen || childStatus == nil {
                termination = SMBForcedTermination(reason: .timeout, beganAt: now)
                kill(-pid, SIGTERM)
            }
            if let termination,
               !sentHardKill,
               now - termination.beganAt >= 2 {
                sentHardKill = true
                kill(-pid, SIGKILL)
            }

            if childStatus == nil {
                var status: Int32 = 0
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid {
                    childStatus = status
                } else if waited == -1 && errno != EINTR {
                    throw SMBCommandRunnerError.systemCall("waitpid", errno)
                }
            }
        }

        if let termination {
            switch termination.reason {
            case .cancelled: throw CancellationError()
            case .timeout: throw SMBCommandRunnerError.timedOut(executable.rawValue, stdout, stderr)
            case .outputLimit: throw SMBCommandRunnerError.outputLimitExceeded
            }
        }

        let status = childStatus ?? 0
        let signal = status & 0x7f
        let exitedNormally = signal == 0
        return SMBCommandResult(
            executable: executable,
            arguments: arguments,
            exitStatus: exitedNormally ? ((status >> 8) & 0xff) : -1,
            terminationSignal: exitedNormally ? nil : signal,
            standardOutput: stdout,
            standardError: stderr
        )
    }

    private static func makeNonBlocking(_ descriptor: Int32) {
        let flags = fcntl(descriptor, F_GETFL)
        if flags >= 0 { _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) }
    }

    static func drain(
        _ descriptor: Int32,
        into data: inout Data,
        isOpen: inout Bool,
        remainingBytes: Int
    ) throws {
        var buffer = [UInt8](repeating: 0, count: 16 * 1_024)
        let originalCount = data.count
        // A continuously writing child must not monopolize this loop and
        // bypass the output bound, cancellation, or the command deadline.
        for _ in 0..<16 {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if count > 0 {
                guard count <= remainingBytes - (data.count - originalCount) else {
                    throw SMBCommandRunnerError.outputLimitExceeded
                }
                data.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                close(descriptor)
                isOpen = false
                return
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else if errno != EINTR {
                throw SMBCommandRunnerError.systemCall("read", errno)
            }
        }
    }

    private static func monotonicTime() -> TimeInterval {
        var value = timespec()
        clock_gettime(CLOCK_MONOTONIC, &value)
        return TimeInterval(value.tv_sec) + TimeInterval(value.tv_nsec) / 1_000_000_000
    }
}

private final class SMBCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

private struct SMBForcedTermination {
    enum Reason {
        case cancelled
        case timeout
        case outputLimit
    }

    let reason: Reason
    let beganAt: TimeInterval
}

public enum SMBCommandRunnerError: Error, LocalizedError, Sendable {
    case invalidTimeout
    case tooManyArguments
    case argumentTooLong
    case nulInArgument
    case executableUnavailable(String)
    case outOfMemory
    case outputLimitExceeded
    case timedOut(String, Data, Data)
    case systemCall(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidTimeout: "The command timeout is invalid."
        case .tooManyArguments: "The command has too many arguments."
        case .argumentTooLong: "A command argument is too long."
        case .nulInArgument: "A command argument contains a null byte."
        case let .executableUnavailable(path): "The required Apple executable is unavailable: \(path)"
        case .outOfMemory: "The command could not allocate its argument list."
        case .outputLimitExceeded: "The command produced more output than is safe to process."
        case let .timedOut(path, _, _): "The command timed out: \(path)"
        case let .systemCall(name, code):
            "\(name) failed: \(String(cString: strerror(code)))"
        }
    }
}
