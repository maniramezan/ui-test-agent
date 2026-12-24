import Darwin
import Foundation
import OSLog
import SwiftCommons

/// A child process of this one and everything it started, as far as the system still links them.
struct ProcessTree: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", ProcessTree.self)
    private static let pollInterval = Duration.milliseconds(20)
    /// How long processes sent SIGKILL get to disappear. One stuck in the kernel can take forever.
    private static let killWait = Duration.seconds(5)

    /// A process by its id and start time, since the system gives an id out again once it is free.
    private struct Member: Hashable {
        let pid: pid_t
        let startSeconds: UInt64
        let startMicroseconds: UInt64
    }

    private let root: Member
    /// Whether the child leads a process group of its own, as Foundation's `Process` starts it. The
    /// group still finds a descendant whose parent has exited, which the parent links no longer do.
    private let ownsGroup: Bool

    /// - Returns: nil when `pid` isn't a running child of this process.
    init?(child pid: pid_t) {
        guard let info = Self.info(pid), info.pbi_ppid == UInt32(getpid()) else {
            return nil
        }
        root = Self.member(info)
        ownsGroup = info.pbi_pgid == UInt32(pid)
    }

    /// Sends SIGTERM to the child alone and leaves its descendants, new ones included, to it for up to
    /// `childGrace`: they may be doing its cleanup. Once the child has exited or that time is over, sends
    /// SIGTERM to every descendant still running, then SIGKILL to what still runs `grace` later. Returns
    /// once none runs. Does nothing when the child itself has already exited: its id and its group's may
    /// belong to someone else by then.
    func terminate(childGrace: Duration, grace: Duration) async {
        guard Self.isRunning(root) else {
            return
        }
        let clock = ContinuousClock()
        let childDeadline = clock.now + childGrace
        // Set once the descendants are signalled too.
        var killAt: ContinuousClock.Instant?
        var members: Set = [root]
        var signalled: [Int32: Set<Member>] = [:]
        var groupInUse = ownsGroup
        while true {
            // Descendants are looked up while they are left alone too: after the child's exit, one in a
            // group of its own can't be found any more.
            if groupInUse {
                let group = Self.members(ofGroup: root.pid)
                // An empty group's id can be given out again, so it isn't asked about twice.
                groupInUse = !group.isEmpty
                members.formUnion(group)
            }
            members = Self.withDescendants(members.filter(Self.isRunning))
            guard !members.isEmpty else {
                return
            }
            let now = clock.now
            if killAt == nil, now >= childDeadline || !Self.isRunning(root) {
                Self.logger.debugPublic(
                    "Stopping descendants count=\(members.count) childExited=\(now < childDeadline)")
                killAt = now + grace
            }
            if let killAt, now >= killAt + Self.killWait {
                Self.logger.errorPublic("Processes outlived SIGKILL count=\(members.count)")
                return
            }
            let signal = killAt.map { now >= $0 } == true ? SIGKILL : SIGTERM
            let targets = killAt == nil ? members.intersection([root]) : members
            let pending = targets.subtracting(signalled[signal, default: []])
            // The child goes first for SIGKILL too: one that waits for its own children would otherwise see
            // them die and could start the next.
            for member in pending.filter({ $0 == root }) + pending.filter({ $0 != root }) where Self.isRunning(member) {
                kill(member.pid, signal)
                signalled[signal, default: []].insert(member)
            }
            try? await Task.sleep(for: Self.pollInterval)
        }
    }

    private static func withDescendants(_ members: Set<Member>) -> Set<Member> {
        var all = members
        var pending = Array(members)
        while let parent = pending.popLast() {
            for pid in pids(sizedBy: { proc_listchildpids(parent.pid, $0, $1) }) {
                // Asked again after the listing: the parent may have exited and its id been reused.
                guard let info = info(pid), info.pbi_ppid == UInt32(parent.pid), isRunning(parent) else {
                    continue
                }
                let child = member(info)
                if all.insert(child).inserted {
                    pending.append(child)
                }
            }
        }
        return all
    }

    private static func members(ofGroup group: pid_t) -> Set<Member> {
        let pids = pids(sizedBy: { proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(group), $0, $1) })
        return Set(pids.compactMap(info).filter { $0.pbi_pgid == UInt32(group) }.map(member))
    }

    /// Calls `list` with a buffer that grows until the ids don't fill it. The buffer starts zeroed, so
    /// the ids are read from it whatever unit `list` counts in.
    private static func pids(sizedBy list: (UnsafeMutableRawPointer?, Int32) -> Int32) -> [pid_t] {
        var capacity = 256
        while true {
            var buffer = [pid_t](repeating: 0, count: capacity)
            _ = buffer.withUnsafeMutableBytes { list($0.baseAddress, Int32($0.count)) }
            if buffer.last == 0 {
                return buffer.filter { $0 > 0 }
            }
            capacity *= 2
        }
    }

    /// Nil for a process that is gone, exited and not yet reaped, or another user's.
    private static func info(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != UInt32(SZOMB) else {
            return nil
        }
        return info
    }

    private static func member(_ info: proc_bsdinfo) -> Member {
        Member(
            pid: pid_t(info.pbi_pid), startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
    }

    private static func isRunning(_ member: Member) -> Bool {
        info(member.pid).map(Self.member) == member
    }
}
