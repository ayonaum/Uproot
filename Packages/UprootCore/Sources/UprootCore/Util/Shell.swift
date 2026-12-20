import Foundation
import os

/// Runs command-line tools that ship with macOS.
enum Shell {
    struct Output: Sendable {
        var status: Int32
        var stdout: String
        var stderr: String
        var succeeded: Bool { status == 0 }
    }

    /// Runs a tool to completion. Returns nil when it cannot be launched.
    ///
    /// A tool still running after `timeout` seconds is killed, so that one stuck `hdiutil` or
    /// `diskutil` cannot hold a scan or a removal for ever; its status then says it did not succeed.
    /// Each output pipe keeps at most `outputLimit` bytes.
    @discardableResult
    static func run(_ executable: String, _ arguments: [String], input: Data? = nil,
                    timeout: TimeInterval = 120, outputLimit: Int = 64 * 1024 * 1024) -> Output? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let stdin = input == nil ? nil : Pipe()
        process.standardInput = stdin ?? FileHandle.nullDevice

        do { try process.run() } catch { return nil }
        let watchdog = DispatchWorkItem {
            // Once the tool exits, its process number can already belong to another program.
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)

        // A tool may fill either pipe before it reads its input.
        let group = DispatchGroup()
        let stdout = drain(out, limit: outputLimit, group: group)
        let stderr = drain(err, limit: outputLimit, group: group)

        if let stdin, let input {
            // A tool that exits without reading must cost an error, not a signal or an exception.
            _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? stdin.fileHandleForWriting.write(contentsOf: input)
            try? stdin.fileHandleForWriting.close()
        }

        process.waitUntilExit()
        watchdog.cancel()
        group.wait()

        return Output(status: process.terminationStatus,
                      stdout: String(decoding: stdout.withLock { $0 }, as: UTF8.self),
                      stderr: String(decoding: stderr.withLock { $0 }, as: UTF8.self))
    }

    /// Keeps the prefix and drains the rest to EOF. Otherwise a full pipe would block the tool.
    private static func drain(_ pipe: Pipe, limit: Int, group: DispatchGroup) -> OSAllocatedUnfairLock<Data> {
        let result = OSAllocatedUnfairLock(initialState: Data())
        DispatchQueue.global().async(group: group) {
            let handle = pipe.fileHandleForReading
            defer { try? handle.close() }
            let descriptor = handle.fileDescriptor
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            var data = Data()
            while true {
                let count = read(descriptor, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                if data.count < limit {
                    data.append(contentsOf: buffer.prefix(min(count, limit - data.count)))
                }
            }
            result.withLock { [data] in $0 = data }
        }
        return result
    }
}
