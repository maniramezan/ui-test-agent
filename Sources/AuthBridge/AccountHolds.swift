import CryptoKit
import Darwin
import Foundation
import OSLog
import SwiftCommons

/// Which emulator accounts a run on this Mac has changed and not yet put back. A run takes a hold
/// before a step changes an account and releases it at flow end, after the restore. While an
/// account is held, other runs' `flow_start` neither recreates it nor checks it against its
/// declaration, so a parallel run can't bring back an account a flow deleted on purpose, or fail
/// on one it disabled. A second run that tries to change a held account fails its step.
///
/// A hold is a file named after the emulator, project and email. It names the run and the amoo
/// process that runs it, by pid and start time: each extension call is a process of its own, and
/// amoo is the parent of every one. Once that process is gone, the hold is stale and is cleared.
/// Every read, check, clear and write happens under one lock on the directory, and a hold is
/// written to a temporary file and renamed into place, so a killed call never leaves half a hold.
struct AccountHolds: Sendable {
    struct Owner: Codable, Equatable, Sendable {
        var pid: Int32
        /// Seconds since 1970 at which the process started; with the pid, it tells a reused pid
        /// from the process that took the hold.
        var started: Double
    }

    struct Hold: Codable, Equatable {
        var run: String
        var owner: Owner
    }

    private static let logger = Logger.forType(subsystem: "UITestAgent", AccountHolds.self)

    let directory: URL
    /// The process whose life a hold lasts: amoo's, the extension's parent.
    let owner: Owner?
    let isAlive: @Sendable (Owner) -> Bool

    init(
        directory: URL,
        owner: Owner? = AccountHolds.process(getppid()),
        isAlive: @escaping @Sendable (Owner) -> Bool = AccountHolds.isRunning
    ) {
        self.directory = directory
        self.owner = owner
        self.isAlive = isAlive
    }

    /// `${XDG_STATE_HOME:-~/.local/state}/uita/auth-holds`, next to the telemetry records.
    static func defaultDirectory(environment: [String: String]) -> URL {
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        let state = environment["XDG_STATE_HOME"].flatMap { $0.hasPrefix("/") ? URL(filePath: $0) : nil }
            ?? home.appending(path: ".local/state")
        return state.appending(path: "uita/auth-holds")
    }

    /// The process with this pid and its start time, or nil when there is none. Pid 1 (launchd,
    /// which adopts the extension once amoo is gone) never owns a hold.
    @Sendable static func process(_ pid: Int32) -> Owner? {
        guard pid > 1 else {
            return nil
        }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        // A zombie (killed, not yet reaped) still answers sysctl but runs nothing.
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_stat != SZOMB else {
            return nil
        }
        let start = info.kp_proc.p_starttime
        return Owner(pid: pid, started: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
    }

    @Sendable static func isRunning(_ owner: Owner) -> Bool {
        process(owner.pid) == owner
    }

    /// Takes the hold for `run`, or keeps it when the run already has it. Fails when another live
    /// run holds the account.
    func take(host: String, projectId: String, email: String, run: String) throws {
        guard let owner else {
            throw AuthError.holdNotTaken(reason: "the amoo process that runs this extension is gone")
        }
        try locked {
            let url = file(host: host, projectId: projectId, email: email)
            if let current = liveHold(url), current.run != run {
                throw AuthError.accountHeld(email: email, holds: directory.path)
            }
            sweepTemporaryFiles()
            let temporary = directory.appending(path: ".\(UUID().uuidString).tmp")
            try JSONEncoder().encode(Hold(run: run, owner: owner)).write(to: temporary)
            guard rename(temporary.path, url.path) == 0 else {
                let reason = String(cString: strerror(errno))
                try? FileManager.default.removeItem(at: temporary)
                throw AuthError.holdNotTaken(reason: reason)
            }
            Self.logger.infoPublic("Took an account hold")
        }
    }

    /// Whether a live run other than `run` holds the account. A stale hold is cleared. Throws when
    /// the holds can't be read, since guessing either way could undo another run's change.
    func isHeld(host: String, projectId: String, email: String, otherThan run: String?) throws -> Bool {
        try locked {
            guard let current = liveHold(file(host: host, projectId: projectId, email: email)) else {
                return false
            }
            return current.run != run
        }
    }

    /// Releases the holds `run` took on these accounts; another run's hold is left alone.
    func release(host: String, projectId: String, emails: [String], run: String) {
        do {
            try locked {
                for email in emails {
                    let url = file(host: host, projectId: projectId, email: email)
                    if let current = read(url), current.run == run {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
            }
            Self.logger.infoPublic("Released \(emails.count) account hold(s)")
        } catch {
            Self.logger.error("Could not release account holds", error: error, context: "count=\(emails.count)")
        }
    }

    /// The hold in `url` when its run's amoo process still runs. A stale or unreadable hold is
    /// removed: writes are atomic, so an unreadable file was never a hold of this tool's.
    private func liveHold(_ url: URL) -> Hold? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        if let current = read(url), isAlive(current.owner) {
            return current
        }
        Self.logger.infoPublic("Cleared a stale account hold")
        try? FileManager.default.removeItem(at: url)
        return nil
    }

    /// Runs `body` holding an exclusive lock on the directory's lock file.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(directory.appending(path: ".lock").path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else {
            throw AuthError.holdNotTaken(reason: String(cString: strerror(errno)))
        }
        defer { close(descriptor) }
        var status = flock(descriptor, LOCK_EX)
        while status != 0, errno == EINTR {
            status = flock(descriptor, LOCK_EX)
        }
        guard status == 0 else {
            throw AuthError.holdNotTaken(reason: String(cString: strerror(errno)))
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    /// Removes temporary files a call killed before its rename left behind; under the lock, no
    /// other call is between write and rename.
    private func sweepTemporaryFiles() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(".") && name.hasSuffix(".tmp") {
            try? FileManager.default.removeItem(at: directory.appending(path: name))
        }
    }

    /// One file per account: the emulator lowercases emails and looks them up ignoring case, and
    /// every loopback spelling of the host is the same emulator.
    private func file(host: String, projectId: String, email: String) -> URL {
        let key = "\(Self.normalized(host))\n\(projectId)\n\(email.lowercased())"
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(digest).json")
    }

    static func normalized(_ host: String) -> String {
        let lowered = host.lowercased()
        var name = lowered
        var port = ""
        if lowered.hasPrefix("["), let close = lowered.firstIndex(of: "]") {
            name = String(lowered[lowered.index(after: lowered.startIndex)..<close])
            port = String(lowered[lowered.index(after: close)...])
        } else if lowered.filter({ $0 == ":" }).count == 1, let colon = lowered.firstIndex(of: ":") {
            name = String(lowered[..<colon])
            port = String(lowered[colon...])
        }
        return (AuthConfig.loopbackHosts.contains(name) ? "loopback" : name) + port
    }

    private func read(_ url: URL) -> Hold? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(Hold.self, from: data)
    }
}
