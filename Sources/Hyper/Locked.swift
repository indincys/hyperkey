import os

/// A value that more than one thread reads and writes, behind a lock.
///
/// Exists because the event tap no longer runs on the main thread (see `HyperTap.queue`),
/// and a handful of facts are shared across that line: the configuration the settings UI
/// writes and the tap reads, and two things the launcher knows that the tap needs. Every
/// access is a short copy in or out; nothing runs under the lock.
final class Locked<Value>: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<Value>

    init(_ value: Value) {
        self.lock = OSAllocatedUnfairLock(uncheckedState: value)
    }

    var current: Value {
        lock.withLockUnchecked { $0 }
    }

    func set(_ newValue: Value) {
        lock.withLockUnchecked { $0 = newValue }
    }

    func mutate<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        try lock.withLockUnchecked(body)
    }
}
