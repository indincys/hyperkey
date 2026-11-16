import Foundation

/// A value that more than one thread reads and writes, behind a lock.
///
/// Exists because the event tap no longer runs on the main thread (see `HyperTap.queue`),
/// and a handful of facts are shared across that line: the configuration the settings UI
/// writes and the tap reads, and two things the launcher knows that the tap needs. Every
/// access is a short copy in or out; nothing runs under the lock.
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) {
        self.value = value
    }

    var current: Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func mutate<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
