import Foundation
import WasmKit

/// Kernel task switching without JSPI.
///
/// unkernel runs every kernel task on a Wasm stack of its own and switches
/// between them through the import `unkernel.wasm_switch_to`, which the
/// JavaScript host implements with JSPI: the current stack is parked on a
/// promise and the next one resumes (or starts at `ret_from_fork`).
///
/// Here every kernel task's stack is an OS thread running its own WasmKit
/// invocation. Exactly one thread runs guest code at a time: a switch hands
/// a baton to the next thread and blocks the current one inside the host
/// function until some later switch hands the baton back. The semaphores
/// order every memory access of one thread before those of the next, so the
/// kernel sees one CPU, as it would under JSPI.
final class TaskSwitcher: @unchecked Sendable {
    /// Thrown out of a parked stack that will never run again; it unwinds
    /// the thread without running guest code.
    struct StackDropped: Error {}

    private enum Wake {
        case resume(prev: UInt64)
        case drop
    }

    private final class Parked: @unchecked Sendable {
        let semaphore = DispatchSemaphore(value: 0)
        var wake: Wake = .drop
    }

    private let lock = NSLock()
    /// Kernel tasks (`struct task_struct *`) parked inside `wasm_switch_to`.
    private var parked: [UInt64: Parked] = [:]

    /// The kernel's `ret_from_fork(prev, next)` export.
    var retFromFork: Function!
    /// Called when a kernel stack ends in a trap.
    var onTrap: (Error) -> Void = { _ in }
    /// Called on a broken switch protocol.
    var onFatal: (String) -> Void = { _ in }

    private(set) var switches = 0
    private(set) var threadsStarted = 0
    var parkedCount: Int { lock.withLock { parked.count } }

    /// The native stack size of each task thread. The interpreter keeps the
    /// guest's frames on its own ``ExecutionStack``, so this only has to fit
    /// the host frames around one invocation.
    static let threadStackSize = 1 << 20

    /// `wasm_switch_to(prev, next, isNew, prevDead) -> prev'`: park `prev` and
    /// run `next`. Returns, on `prev`'s thread, the task that later switched
    /// back to `prev`.
    func switchTo(prev: UInt64, next: UInt64, isNew: Bool, prevDead: Bool) throws -> UInt64 {
        let me: Parked? = prevDead ? nil : Parked()
        var dropped: Parked?
        var target: Parked?
        lock.withLock {
            switches += 1
            // Registered before `next` can run, so that it can switch back at once.
            if let me { parked[prev] = me }
            if isNew {
                // A parked task can restart on a fresh stack (park.c); its old
                // stack never runs again.
                dropped = parked.removeValue(forKey: next)
            } else {
                target = parked.removeValue(forKey: next)
            }
        }
        if let dropped {
            dropped.wake = .drop
            dropped.semaphore.signal()
        }
        if isNew {
            startTask(prev: prev, next: next)
        } else if let target {
            target.wake = .resume(prev: prev)
            target.semaphore.signal()
        } else {
            onFatal("switch to unknown task 0x\(String(next, radix: 16))")
        }
        guard let me else { throw StackDropped() }
        me.semaphore.wait()
        switch me.wake {
        case .resume(let p): return p
        case .drop: throw StackDropped()
        }
    }

    /// Runs `entry` as the first kernel stack (`_start`) on a thread of its own.
    func startBoot(name: String, _ entry: @escaping @Sendable () throws -> Void) {
        spawn(name: name) { [self] in
            do {
                try entry()
                onFatal("\(name) returned")
            } catch is StackDropped {
            } catch {
                onTrap(error)
            }
        }
    }

    private func startTask(prev: UInt64, next: UInt64) {
        nonisolated(unsafe) let retFromFork = self.retFromFork!
        spawn(name: "kernel task 0x\(String(next, radix: 16))") { [self] in
            do {
                try retFromFork.invoke([.i64(prev), .i64(next)])
                onFatal("task returned from ret_from_fork")
            } catch is StackDropped {
            } catch {
                onTrap(error)
            }
        }
    }

    private func spawn(name: String, _ body: @escaping @Sendable () -> Void) {
        lock.withLock { threadsStarted += 1 }
        let thread = Thread(block: body)
        thread.name = name
        thread.stackSize = Self.threadStackSize
        thread.start()
    }
}
