import CryptoKit
import Foundation
import os
import UprootCore

/// Administrator rights by way of the standard macOS password prompt.
///
/// The app writes the root script to a file of its own, in the user's private temporary folder,
/// and starts `/usr/bin/osascript` as a child process with one line of AppleScript on its input:
/// `do shell script … with administrator privileges`, which is what puts up the prompt. Root then
/// copies the file into one of its own, checks it against the SHA-256 the app computed from what
/// it wrote, and runs that copy (`PrivilegedLaunch`). Doing this in a separate process keeps the
/// window responsive while the prompt is open and while root is at work.
///
/// There is no mode in which Uproot itself asks for the password on another program's behalf.
/// An earlier design ran a second copy of the app for this, checking that its parent was Uproot;
/// a program could pass that check by turning itself into Uproot with `exec` after starting the
/// helper, and have the prompt appear in Uproot's name for a script of its own.
enum ElevationHelper {
    /// The elevator the app hands to the remover.
    struct Elevator: PrivilegeElevator {
        func runAsRoot(script: String) async throws -> String {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try ElevationHelper.run(script) })
                }
            }
        }
    }

    private static let prompt = "Uproot нужны права администратора, чтобы удалить выбранные объекты."

    /// Runs `script` as root and returns what it printed. Without `asAdministrator` the same way
    /// runs it as the current user, which is how the plumbing can be checked without a password.
    static func run(_ script: String, asAdministrator: Bool = true) throws -> String {
        let contents = Data(script.utf8)
        let file = try writeScript(contents)
        defer { unlink(file) }
        let digest = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        let command = PrivilegedLaunch.command(scriptPath: file, sha256: digest)
        let source = appleScript(running: command, asAdministrator: asAdministrator)

        logger.info("Asking for administrator rights to run a script of \(contents.count) bytes")
        let result = try runOsascript(source)
        if result.status == 0 {
            logger.info("The script ran as root")
            return result.stdout
        }
        // osascript reports the error number in brackets: -128 is Cancel in the password prompt.
        if result.stderr.contains("(-128)") {
            logger.info("The password prompt was cancelled")
            throw ElevationError.cancelled
        }
        if result.stderr.contains("(\(PrivilegedLaunch.alteredScriptStatus))") {
            logger.error("Root refused a script that changed after it was written")
            throw ElevationError.failed("Скрипт удаления изменился до запуска, поэтому ничего не выполнено.")
        }
        if result.stderr.contains("(\(PrivilegedLaunch.unreadableScriptStatus))") {
            logger.error("Root could not read the script file")
            throw ElevationError.failed("Не удалось передать скрипт удаления, поэтому ничего не выполнено.")
        }
        let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        logger.error("osascript ended with status \(result.status): \(message, privacy: .private)")
        throw ElevationError.failed(message.isEmpty ? "osascript: код \(result.status)" : message)
    }

    private static let logger = Logger(subsystem: "app.uproot.Uproot", category: "elevation")

    /// One line of AppleScript. The command goes into an AppleScript string, so its backslashes
    /// and quotes are escaped; everything inside the command is already quoted for the shell.
    static func appleScript(running command: String, asAdministrator: Bool = true) -> String {
        func literal(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let rights = asAdministrator ? " with prompt \(literal(prompt)) with administrator privileges" : ""
        return "do shell script \(literal(command))\(rights) without altering line endings"
    }

    /// Writes the script to a new file that only the user can read. A name that is taken, or a
    /// link put in its way, makes the write fail instead of writing somewhere else.
    private static func writeScript(_ contents: Data) throws -> String {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("uproot-\(UUID().uuidString).sh").path
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw ElevationError.failed("Не удалось подготовить скрипт удаления: \(String(cString: strerror(errno))).")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: contents)
            try handle.close()
        } catch {
            unlink(path)
            throw ElevationError.failed("Не удалось подготовить скрипт удаления: \(error.localizedDescription)")
        }
        return path
    }

    private struct Output {
        var status: Int32
        var stdout: String
        var stderr: String
    }

    /// Runs osascript with the AppleScript on its input. Both pipes are read at the same time:
    /// read one after the other, a full error pipe would leave osascript and the app waiting
    /// on each other.
    private static func runOsascript(_ source: String) throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = []
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        do {
            try process.run()
        } catch {
            throw ElevationError.failed(error.localizedDescription)
        }

        let group = DispatchGroup()
        let printed = Collected(), complaint = Collected()
        for (pipe, sink) in [(output, printed), (errors, complaint)] {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                sink.set(pipe.fileHandleForReading.readDataToEndOfFile())
                group.leave()
            }
        }
        // Should osascript exit before it reads, the write must fail quietly: by default it would
        // raise SIGPIPE or an Objective-C exception and take the app down.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? input.fileHandleForWriting.write(contentsOf: Data(source.utf8))
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
        group.wait()

        // A process killed by a signal has not reported anything, whatever its status number.
        let status = process.terminationReason == .exit ? process.terminationStatus : -1
        return Output(status: status, stdout: String(decoding: printed.get(), as: UTF8.self),
                      stderr: String(decoding: complaint.get(), as: UTF8.self))
    }

    /// Carries bytes out of a reader thread.
    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func set(_ value: Data) { lock.withLock { data = value } }
        func get() -> Data { lock.withLock { data } }
    }
}
