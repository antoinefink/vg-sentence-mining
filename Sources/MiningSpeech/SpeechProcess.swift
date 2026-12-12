import Darwin
import Foundation

/// A helper can inherit a pipe and keep it open after our direct child exits.
/// Check the process between waits instead of relying on EOF or a broken pipe.
enum SpeechProcess {
    /// Use the selected managed Python environment, even when launched from
    /// a terminal that has activated a different virtual environment.
    static func environment(from source: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var clean = source.filter { key, _ in
            !key.hasPrefix("UV_") && !key.hasPrefix("PIP_") && !key.hasPrefix("PYTHON") && !key.hasPrefix("HF_")
                && key != "VIRTUAL_ENV" && key != "__PYVENV_LAUNCHER__" && key != "TRANSCRIBE_LIBRARY"
        }
        clean["PYTHONNOUSERSITE"] = "1"
        return clean
    }

    static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if process.isRunning, process.processIdentifier == pid { kill(pid, SIGKILL) }
        }
    }

    static func read(from handle: FileHandle, process: Process, cancelled: () -> Bool) throws -> Data {
        let fd = handle.fileDescriptor
        while !cancelled() {
            // Read any final buffered bytes even if the child has already exited.
            let running = process.isRunning
            if try ready(fd, for: POLLIN, timeout: running ? 100 : 0) {
                var data = Data(count: 64 * 1024)
                let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                data.count = count
                return data
            }
            if !running { break }
        }
        return Data()
    }

    static func makeNonblocking(_ handle: FileHandle) throws {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func configureWriter(_ handle: FileHandle) throws {
        try makeNonblocking(handle)
        guard fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func write(_ data: Data, to handle: FileHandle, process: Process, cancelled: () -> Bool) throws {
        let fd = handle.fileDescriptor
        try data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                guard !cancelled(), process.isRunning else { throw POSIXError(.EPIPE) }
                let count = Darwin.write(fd, start.advanced(by: offset), bytes.count - offset)
                if count > 0 { offset += count; continue }
                if count < 0, errno == EINTR { continue }
                if count < 0, errno == EAGAIN {
                    _ = try ready(fd, for: POLLOUT, timeout: 100)
                    continue
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    private static func ready(_ fd: Int32, for event: Int32, timeout: Int32) throws -> Bool {
        var state = pollfd(fd: fd, events: Int16(event), revents: 0)
        while true {
            let result = poll(&state, 1, timeout)
            if result >= 0 { return result > 0 }
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }
}
