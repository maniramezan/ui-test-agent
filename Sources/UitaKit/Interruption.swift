import Darwin
import Dispatch
import OSLog
import SwiftCommons
import Synchronization

/// Lets work stop the commands it started before a signal ends this process. Foundation's `Process`
/// gives each command a process group of its own, so neither Ctrl-C nor a signal sent to this process
/// or its group reaches them.
public enum Interruption {
    private static let logger = Logger.forType(subsystem: "UITestAgent", Interruption.self)
    private static let signals = [SIGINT, SIGTERM, SIGHUP]

    private struct State {
        var received: Int32?
        var cancel: (@Sendable () -> Void)?
    }

    private final class Received: Sendable {
        private let state = Mutex(State())

        var signal: Int32? {
            state.withLock { $0.received }
        }

        /// Keeps the first signal; the ones after it change nothing.
        func record(_ signal: Int32) {
            let cancel = state.withLock { state in
                state.received = state.received ?? signal
                return state.cancel
            }
            cancel?()
        }

        /// Calls `cancel` once a signal arrives, or now if one has.
        func onSignal(_ cancel: @escaping @Sendable () -> Void) {
            let arrived = state.withLock { state in
                state.cancel = cancel
                return state.received != nil
            }
            if arrived {
                cancel()
            }
        }
    }

    /// Runs `operation` in a task that SIGINT, SIGTERM and SIGHUP cancel. After such a signal this
    /// doesn't return: once `operation` has ended, the process ends by that signal. A signal the
    /// process already ignored, as `nohup` arranges for SIGHUP, stays ignored.
    public static func run<Value: Sendable>(_ operation: @escaping @Sendable () async -> Value) async -> Value {
        let received = Received()
        let queue = DispatchQueue(label: "UITestAgent.Interruption")
        // A dispatch source only sees a signal whose default action doesn't end the process first.
        // `Process` gives a command the default actions back, so it doesn't inherit these.
        let watched = signals.compactMap { signal -> (signal: Int32, previous: sigaction, source: any DispatchSourceSignal)? in
            var previous = sigaction()
            guard sigaction(signal, nil, &previous) == 0, !isIgnored(previous) else {
                return nil
            }
            setHandler(SIG_IGN, for: signal)
            let source = DispatchSource.makeSignalSource(signal: signal, queue: queue)
            source.setEventHandler {
                logger.infoPublic("Stopping on a signal signal=\(signal)")
                received.record(signal)
            }
            source.activate()
            return (signal, previous, source)
        }
        let task = Task { await operation() }
        received.onSignal { task.cancel() }
        let value = await task.value
        for entry in watched {
            var previous = entry.previous
            sigaction(entry.signal, &previous, nil)
            entry.source.cancel()
        }
        // Lets a handler already under way finish.
        queue.sync {}
        if let signal = received.signal {
            logger.infoPublic("Ending by the signal signal=\(signal)")
            end(by: signal)
        }
        return value
    }

    private static func isIgnored(_ action: sigaction) -> Bool {
        unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
    }

    private static func setHandler(_ handler: sig_t?, for signal: Int32) {
        var action = sigaction()
        action.__sigaction_u.__sa_handler = handler
        sigaction(signal, &action, nil)
    }

    private static func end(by signal: Int32) -> Never {
        setHandler(SIG_DFL, for: signal)
        // `raise` fails on a dispatch worker thread, so the signal goes to the whole process, and this
        // thread unblocks it in case every other one blocks it.
        var set = sigset_t()
        sigemptyset(&set)
        sigaddset(&set, signal)
        pthread_sigmask(SIG_UNBLOCK, &set, nil)
        kill(getpid(), signal)
        // The signal can take a moment to end the process from another thread.
        sleep(5)
        _exit(128 + signal)
    }
}
