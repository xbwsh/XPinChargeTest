import Foundation
import Darwin
import XPinCore

typealias Subprocess = XPinCore.Subprocess
typealias CommandError = XPinCore.CommandError

/// One private helper per device, called only on its serial I/O queue. A timed-out
/// pipe must be discarded so late responses cannot become a new sample.
final class HelperChannel {
    private let process = Process()
    private let request = Pipe()
    private let response = Pipe()
    private var ready = false
    private let initialTimeout: Double
    private let timeout: Double

    init(helper: URL, key: String, initialTimeout: Double = 13, timeout: Double = 2) throws {
        self.initialTimeout = initialTimeout
        self.timeout = timeout
        process.executableURL = helper
        process.arguments = ["stream", key]
        process.standardInput = request
        process.standardOutput = response
        process.standardError = FileHandle.nullDevice
        guard fcntl(request.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try process.run()
    }

    deinit {
        try? request.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        try? response.fileHandleForReading.close()
    }

    func read() -> String? {
        guard process.isRunning else { return nil }
        var command: UInt8 = 0x42 // B
        guard Darwin.write(request.fileHandleForWriting.fileDescriptor, &command, 1) == 1 else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + (ready ? timeout : initialTimeout)
        var data = Data()
        let fd = response.fileHandleForReading.fileDescriptor
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 1024)
        while data.count < 8192 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return nil }
            let result = poll(&descriptor, 1, Int32(ceil(remaining * 1000)))
            if result < 0 && errno == EINTR { continue }
            guard result > 0, descriptor.revents & Int16(POLLIN) != 0 else { return nil }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer.prefix(count))
            if data.last == 0 {
                ready = true
                return String(data: data.dropLast(), encoding: .utf8)
            }
        }
        return nil
    }
}
