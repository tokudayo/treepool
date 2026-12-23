import Foundation
import Dispatch

public struct CommandResult: Sendable {
    public let stdout: String
    public let stderr: String
    public let status: Int32
}

public enum ProcessRunner {
    /// Git exports these to hooks and aliases. Inherited values would redirect commands away from `directory`.
    private static let repositoryVariables: Set<String> = [
        "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_PREFIX",
        "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE",
    ]

    @discardableResult
    public static func run(
        _ executable: String,
        _ arguments: [String],
        directory: URL? = nil,
        environment: [String: String]? = nil,
        streamOutput: Bool = false,
        allowFailure: Bool = false
    ) throws -> CommandResult {
        let process = Process()
        // waitUntilExit pumps a run loop and adds polling latency to short commands on macOS.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        process.executableURL = executable.hasPrefix("/")
            ? URL(fileURLWithPath: executable)
            : URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = executable.hasPrefix("/") ? arguments : [executable] + arguments
        process.currentDirectoryURL = directory
        process.environment = ProcessInfo.processInfo.environment
            .filter { !repositoryVariables.contains($0.key) }
            .merging(environment ?? [:]) { _, new in new }

        if streamOutput {
            process.standardOutput = FileHandle.standardError
            process.standardError = FileHandle.standardError
            do {
                try process.run()
            } catch {
                throw TreepoolError.git("\(executable): \(error.localizedDescription)")
            }
            exited.wait()
            let result = CommandResult(stdout: "", stderr: "", status: process.terminationStatus)
            if !allowFailure && result.status != 0 {
                throw TreepoolError.git("\(executable) exited with status \(result.status)")
            }
            return result
        }

        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("twt-process-\(UUID().uuidString)")
        let stdoutURL = temporary.appendingPathExtension("stdout")
        let stderrURL = temporary.appendingPathExtension("stderr")
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        guard FileManager.default.createFile(atPath: stdoutURL.path, contents: nil, attributes: attributes) else {
            throw TreepoolError.git("\(executable): could not create stdout capture file")
        }
        defer { try? FileManager.default.removeItem(at: stdoutURL) }
        guard FileManager.default.createFile(atPath: stderrURL.path, contents: nil, attributes: attributes) else {
            throw TreepoolError.git("\(executable): could not create stderr capture file")
        }
        defer { try? FileManager.default.removeItem(at: stderrURL) }
        guard let stdout = FileHandle(forWritingAtPath: stdoutURL.path),
              let stderr = FileHandle(forWritingAtPath: stderrURL.path) else {
            throw TreepoolError.git("\(executable): could not open output capture files")
        }
        defer {
            try? stdout.close()
            try? stderr.close()
        }
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw TreepoolError.git("\(executable): \(error.localizedDescription)")
        }
        exited.wait()
        try? stdout.close()
        try? stderr.close()
        let output = try readOutput(at: stdoutURL, executable: executable)
        let error = try readOutput(at: stderrURL, executable: executable)
        let result = CommandResult(
            stdout: output,
            stderr: error,
            status: process.terminationStatus
        )
        if !allowFailure && result.status != 0 {
            throw TreepoolError.git(result.stderr.isEmpty ? result.stdout : result.stderr)
        }
        return result
    }

    private static func readOutput(at url: URL, executable: String) throws -> String {
        do {
            return String(decoding: try Data(contentsOf: url), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            throw TreepoolError.git("\(executable): could not read \(url.pathExtension) capture: \(error.localizedDescription)")
        }
    }
}
