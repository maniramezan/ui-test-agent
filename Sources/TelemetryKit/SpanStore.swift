import ExtensionKit
import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// The local record file: one OTLP/JSON request per line. Several processes write at once (one
/// extension call per flow step, runs in parallel), so every change happens under a file lock.
public struct SpanStore: Sendable {
    public let paths: TelemetryPaths
    /// Past this size the file becomes `spans.1.jsonl`, replacing the one before.
    public let rotationBytes: Int

    /// A record is dropped, not waited for, when another process holds the lock this long (1 s).
    static let lockAttempts = 100
    static let lockRetryMicroseconds: useconds_t = 10_000

    public init(paths: TelemetryPaths, rotationBytes: Int = 1 << 20) {
        self.paths = paths
        self.rotationBytes = rotationBytes
    }

    public func append(_ line: Data) throws {
        try locked {
            let manager = FileManager.default
            let size = (try? manager.attributesOfItem(atPath: paths.spans.path)[.size] as? Int) ?? 0
            if size > 0, size + line.count + 1 > rotationBytes {
                if manager.fileExists(atPath: paths.previousSpans.path) {
                    try manager.removeItem(at: paths.previousSpans)
                }
                try manager.moveItem(at: paths.spans, to: paths.previousSpans)
                try writeCursor(0)
            }
            if !manager.fileExists(atPath: paths.spans.path) {
                manager.createFile(atPath: paths.spans.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            let handle = try FileHandle(forWritingTo: paths.spans)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line + Data("\n".utf8))
        }
    }

    /// Every stored line, oldest first.
    public func lines() throws -> [Data] {
        guard FileManager.default.fileExists(atPath: paths.directory.path) else {
            return []
        }
        return try locked {
            [paths.previousSpans, paths.spans].flatMap { url in
                ((try? Data(contentsOf: url)) ?? Data()).split(separator: UInt8(ascii: "\n")).map { Data($0) }
            }
        }
    }

    public func deleteAll() throws {
        guard FileManager.default.fileExists(atPath: paths.directory.path) else {
            return
        }
        try locked {
            for url in [paths.spans, paths.previousSpans, paths.cursor] where FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Hands the lines not yet exported to `send`, and moves the cursor past them when it returns
    /// true. Lines that were rotated away before an export are not sent.
    /// The lock is held to read and to move the cursor, not while sending, so an append never
    /// waits on a collector. Two exports at once may send the same lines twice.
    public func exportPending(_ send: ([Data]) async -> Bool) async throws -> Int {
        guard FileManager.default.fileExists(atPath: paths.spans.path) else {
            return 0
        }
        let (pending, end, file) = try locked {
            let data = (try? Data(contentsOf: paths.spans)) ?? Data()
            let cursor = readCursor()
            let start = cursor <= data.count ? cursor : 0
            return (data[start...].split(separator: UInt8(ascii: "\n")).map { Data($0) }, data.count, fileNumber())
        }
        guard !pending.isEmpty, await send(pending) else {
            return 0
        }
        try locked {
            if fileNumber() == file, readCursor() < end {
                try writeCursor(end)
            }
        }
        return pending.count
    }

    /// Tells a rotated file from the one an export read.
    private func fileNumber() -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: paths.spans.path))?[.systemFileNumber] as? Int
    }

    private func readCursor() -> Int {
        (try? String(contentsOf: paths.cursor, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
    }

    private func writeCursor(_ offset: Int) throws {
        try Data(String(offset).utf8).write(to: paths.cursor, options: .atomic)
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        let lock = try acquire()
        defer { release(lock) }
        return try body()
    }

    private func acquire() throws -> Int32 {
        try FileManager.default.createDirectory(
            at: paths.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(paths.lock.path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        for _ in 0..<Self.lockAttempts {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                return descriptor
            }
            usleep(Self.lockRetryMicroseconds)
        }
        close(descriptor)
        throw CocoaError(.fileLocking)
    }

    private func release(_ descriptor: Int32) {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

/// Sends stored lines to a collector as OTLP/HTTP with a JSON body.
public struct OTLPExporter: Sendable {
    private let transport: any HTTPTransport

    public init(transport: any HTTPTransport = URLSessionTransport()) {
        self.transport = transport
    }

    /// Joins the lines' `resourceSpans` into one request body and posts it.
    /// - Returns: whether the collector answered 2xx.
    public func send(_ lines: [Data], url: URL, headers: [String: String], timeout: Duration) async -> Bool {
        var resourceSpans: [Any] = []
        for line in lines {
            if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                let spans = object["resourceSpans"] as? [Any]
            {
                resourceSpans += spans
            }
        }
        guard !resourceSpans.isEmpty,
            let body = try? JSONSerialization.data(withJSONObject: ["resourceSpans": resourceSpans])
        else {
            return true
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        guard let (_, response) = try? await transport.send(request) else {
            return false
        }
        return (200..<300).contains(response.statusCode)
    }
}
