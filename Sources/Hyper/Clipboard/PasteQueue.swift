import Darwin
import Foundation
import os

/// The batch-paste queue: collect several things in one pass, then dispense them one
/// per keystroke in the order they were collected.
///
/// Collecting is explicit (its own hyper binding) rather than a mode that reinterprets
/// ⌘C. That means ⌘C and ⌘V keep working exactly as they always have, there is no
/// state the user has to remember being in, and nothing can end up in the queue by
/// accident.
///
/// Holds record identifiers, not payloads, so a queued entry stays in step with the
/// store — deleting it from the history removes it from the queue too.
///
/// The identifiers are mirrored to `queue.json` next to the history. Collecting a dozen
/// paragraphs and then losing them to a restart — or to a crash, or to the app being
/// quit by mistake — is work the user cannot get back by any other means, and the file
/// is a few hundred bytes. Mutation is main-thread only, like `ClipStore`; the write is
/// debounced onto a background queue.
final class PasteQueue {
    /// A dequeue is a two-phase operation. Preparing reserves the current head without
    /// changing `ids`; only a successful paste delivery may commit it. The nonce keeps
    /// a stale completion from removing an entry reserved by a later attempt.
    struct DequeueTicket: Equatable {
        fileprivate let id: UUID
        fileprivate let nonce: UUID
    }

    enum DequeueCommitFailure: Equatable {
        case invalidated(expectedID: UUID, currentHead: UUID?)
        case persistenceFailed(id: UUID)
    }

    enum DequeueCommitResult: Equatable {
        case committed(UUID)
        case failed(DequeueCommitFailure)
    }

    enum FlushResult: Equatable {
        case drained
        case timedOut(timeout: TimeInterval)
        case writeFailed
        case superseded

        var succeeded: Bool {
            if case .drained = self { return true }
            return false
        }
    }

    private final class PersistenceCompletion {
        private let lock = NSLock()
        private var value: Bool??

        func store(_ value: Bool?) {
            lock.lock()
            self.value = .some(value)
            lock.unlock()
        }

        func load() -> Bool?? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private let log = Logger(subsystem: Hyper.subsystem, category: "clipboard.queue")

    private(set) var ids: [UUID] = []

    /// Injectable so tests can point at a temporary file instead of the real queue.
    private let storeURL: URL

    private let io = DispatchQueue(
        label: "com.indincys.hyper.pastequeue", qos: .utility, autoreleaseFrequency: .workItem
    )
    private let encoder = JSONEncoder()
    private var directoryEnsured = false
    private let persistenceBarrier: () -> Void
    private let preCommitBarrier: () -> Void
    private let epochLock = NSLock()
    private var persistenceEpoch: UInt64 = 0
    private var dataVersion: UInt64 = 0
    private var persistedVersion: UInt64 = 0
    private var flushWorkItem: DispatchWorkItem?
    private var restored = false
    private var preparedDequeue: DequeueTicket?

    init(
        storeURL: URL = ClipStore.directory.appendingPathComponent("queue.json"),
        persistenceBarrier: @escaping () -> Void = {},
        preCommitBarrier: @escaping () -> Void = {}
    ) {
        self.storeURL = storeURL
        self.persistenceBarrier = persistenceBarrier
        self.preCommitBarrier = preCommitBarrier
    }

    var isEmpty: Bool { ids.isEmpty }
    var count: Int { ids.count }

    /// Position of the next entry to be dispensed, 1-based, for display.
    var position: Int { ids.isEmpty ? 0 : 1 }

    func enqueue(_ id: UUID) {
        // Re-collecting the same entry moves it to the end rather than queueing it
        // twice; queueing the same thing twice is almost always a slip.
        ids.removeAll { $0 == id }
        ids.append(id)
        markDirtyAndScheduleFlush()
    }

    func enqueue(contentsOf newIDs: [UUID]) {
        guard !newIDs.isEmpty else { return }
        var seen = Set<UUID>(minimumCapacity: newIDs.count)
        var dedupedReversed: [UUID] = []
        dedupedReversed.reserveCapacity(newIDs.count)
        for id in newIDs.reversed() {
            if seen.insert(id).inserted {
                dedupedReversed.append(id)
            }
        }
        ids.removeAll { seen.contains($0) }
        ids.append(contentsOf: dedupedReversed.reversed())
        markDirtyAndScheduleFlush()
    }

    func dequeue() -> UUID? {
        guard let ticket = prepareDequeue() else { return nil }
        guard case .committed(let id) = commitDequeue(ticket) else { return nil }
        return id
    }

    func peek() -> UUID? { ids.first }

    /// Reserves, but deliberately does not remove, the head entry.
    func prepareDequeue() -> DequeueTicket? {
        guard preparedDequeue == nil, let id = ids.first else { return nil }
        let ticket = DequeueTicket(id: id, nonce: UUID())
        preparedDequeue = ticket
        return ticket
    }

    /// Removes exactly the head represented by `ticket`. A successful return is also a
    /// durability boundary: the new queue is on disk before this method reports that the
    /// item was consumed. A stale activation completion can therefore neither remove the
    /// wrong item nor claim success after the user reordered the queue.
    @discardableResult
    func commitDequeue(_ ticket: DequeueTicket) -> DequeueCommitResult {
        guard preparedDequeue == ticket, ids.first == ticket.id else {
            if preparedDequeue == ticket { preparedDequeue = nil }
            return .failed(
                .invalidated(expectedID: ticket.id, currentHead: ids.first)
            )
        }

        let remaining = Array(ids.dropFirst())
        flushWorkItem?.cancel()
        flushWorkItem = nil
        if restored {
            let (epoch, version) = nextPersistenceEpoch(bumpDataVersion: true)
            var persisted = false
            // Every queued write runs on `io`. Waiting behind any write that was already
            // executing and then writing the committed snapshot last prevents an older,
            // debounced enqueue from resurrecting the consumed head after a process kill.
            io.sync {
                persisted = persist(remaining, epoch: epoch, version: version) == true
            }
            guard persisted else {
                preparedDequeue = nil
                markDirtyAndScheduleFlush()
                return .failed(.persistenceFailed(id: ticket.id))
            }
        }

        preparedDequeue = nil
        ids = remaining
        return .committed(ticket.id)
    }

    /// Releases the reservation after any preparation/activation/event failure. No
    /// persistence is scheduled because the durable queue never changed.
    func rollbackDequeue(_ ticket: DequeueTicket) {
        guard preparedDequeue == ticket else { return }
        preparedDequeue = nil
    }

    func remove(_ id: UUID) {
        let before = ids.count
        ids.removeAll { $0 == id }
        if preparedDequeue?.id == id { preparedDequeue = nil }
        if ids.count != before { markDirtyAndScheduleFlush() }
    }

    /// Removes every matching identifier in a single pass and reports whether the queue
    /// actually changed, so callers can avoid spurious notifications and disk writes.
    @discardableResult
    func remove(contentsOf doomed: Set<UUID>) -> Bool {
        guard !doomed.isEmpty, !ids.isEmpty else { return false }
        let before = ids.count
        ids.removeAll { doomed.contains($0) }
        if let prepared = preparedDequeue, doomed.contains(prepared.id) {
            preparedDequeue = nil
        }
        guard ids.count != before else { return false }
        markDirtyAndScheduleFlush()
        return true
    }

    /// Swaps an entry with its neighbour towards the front. Collecting rarely happens in
    /// the order things have to come out in, and reordering by hand is cheaper than
    /// emptying the queue and starting again.
    ///
    /// Silent at the ends rather than an error: the menu item stays enabled, and the
    /// answer to "上移" on the first entry is simply that nothing moves.
    func moveUp(_ id: UUID) {
        guard let index = ids.firstIndex(of: id), index > 0 else { return }
        ids.swapAt(index, index - 1)
        markDirtyAndScheduleFlush()
    }

    func moveDown(_ id: UUID) {
        guard let index = ids.firstIndex(of: id), index < ids.count - 1 else { return }
        ids.swapAt(index, index + 1)
        markDirtyAndScheduleFlush()
    }

    func clear() {
        guard !ids.isEmpty else { return }
        ids.removeAll()
        preparedDequeue = nil
        markDirtyAndScheduleFlush()
    }

    /// Drops entries whose records are gone, so a queue can never dispense a hole.
    func prune(against live: Set<UUID>) {
        let before = ids.count
        ids.removeAll { !live.contains($0) }
        if let preparedDequeue, !live.contains(preparedDequeue.id) {
            self.preparedDequeue = nil
        }
        guard ids.count != before else { return }
        log.info("queue pruned: \(before - self.ids.count) entries no longer in the history")
        markDirtyAndScheduleFlush()
    }

    // MARK: - Persistence

    /// Reads the queue back off disk. Synchronous on purpose: the file holds at most a
    /// few dozen UUIDs, and the menu bar wants the right depth on the first draw rather
    /// than a zero that corrects itself a moment later.
    func restore() {
        guard !restored else { return }
        restored = true
        guard let data = try? Data(contentsOf: storeURL) else { return }
        guard let decoded = try? JSONDecoder().decode([UUID].self, from: data) else {
            // A queue is a convenience, not a record of anything; a file that will not
            // decode is worth one log line and nothing more. It gets overwritten by the
            // next change.
            log.error("queue file is unreadable; starting with an empty queue")
            return
        }
        ids = decoded
        log.info("paste queue restored: \(self.ids.count) entries")
    }

    private func markDirtyAndScheduleFlush() {
        scheduleFlush(bumpDataVersion: true)
    }

    /// Debounced: dequeueing five entries in a row produces one write, not five.
    ///
    /// Nothing is written before `restore()` has run. `restore` only happens when the
    /// clipboard feature starts, so with the feature switched off `ids` is an empty array
    /// that was never read from disk — and writing it out would destroy a queue the user
    /// collected during their last session.
    private func scheduleFlush(bumpDataVersion: Bool = false) {
        flushWorkItem?.cancel()
        flushWorkItem = nil
        guard restored else { return }
        let snapshot = ids
        let (epoch, version) = nextPersistenceEpoch(bumpDataVersion: bumpDataVersion)
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            _ = self.persist(snapshot, epoch: epoch, version: version)
        }
        flushWorkItem = item
        io.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    /// Gives the latest queue snapshot a bounded opportunity to become durable. The
    /// write remains queued after a timeout, but its epoch is checked immediately before
    /// touching the canonical file; any later mutation supersedes it and schedules the
    /// newer snapshot behind it.
    ///
    /// Guarded like `scheduleFlush`: quitting with the clipboard feature switched off
    /// reaches this through `applicationWillTerminate`, and an unrestored queue would
    /// write `[]` over whatever the user had collected.
    func flushPendingWrites(timeout: TimeInterval) -> FlushResult {
        flushWorkItem?.cancel()
        flushWorkItem = nil
        guard restored else {
            log.info("queue flush skipped: nothing was restored, so there is nothing to save")
            return .drained
        }
        guard isDirty else { return .drained }

        let boundedTimeout = max(0, timeout)
        let snapshot = ids
        let (epoch, version) = nextPersistenceEpoch(bumpDataVersion: false)
        let completion = PersistenceCompletion()
        let finished = DispatchSemaphore(value: 0)
        io.async { [weak self] in
            defer { finished.signal() }
            completion.store(self?.persist(snapshot, epoch: epoch, version: version))
        }

        guard finished.wait(timeout: .now() + boundedTimeout) == .success else {
            return .timedOut(timeout: boundedTimeout)
        }
        guard let stored = completion.load() else { return .writeFailed }
        guard let persisted = stored else { return .superseded }
        return persisted ? .drained : .writeFailed
    }

    /// Compatibility wrapper for non-termination call sites. It is deliberately bounded;
    /// shutdown uses `flushPendingWrites(timeout:)` directly so queue and store share one
    /// caller-provided budget.
    func flushNow() {
        _ = flushPendingWrites(timeout: 2)
    }

    private var isDirty: Bool {
        epochLock.lock()
        defer { epochLock.unlock() }
        return dataVersion != persistedVersion
    }

    private func nextPersistenceEpoch(bumpDataVersion: Bool) -> (epoch: UInt64, version: UInt64) {
        epochLock.lock()
        defer { epochLock.unlock() }
        persistenceEpoch &+= 1
        if bumpDataVersion {
            dataVersion &+= 1
        }
        return (persistenceEpoch, dataVersion)
    }

    private func isCurrentPersistenceEpoch(_ epoch: UInt64) -> Bool {
        epochLock.lock()
        defer { epochLock.unlock() }
        return persistenceEpoch == epoch
    }

    /// Nil means a newer snapshot superseded this work before the canonical write.
    /// Payload bytes are staged without holding `epochLock`. The only locked section is
    /// the second epoch check plus the short same-directory atomic replacement, so a
    /// new mutation can invalidate blocked staging work but can never slip between the
    /// authoritative check and publication of `queue.json`.
    private func persist(_ snapshot: [UUID], epoch: UInt64, version: UInt64) -> Bool? {
        persistenceBarrier()
        guard isCurrentPersistenceEpoch(epoch) else { return nil }
        guard let stagedURL = stage(snapshot) else {
            return false
        }
        guard isCurrentPersistenceEpoch(epoch) else {
            _ = Darwin.unlink(stagedURL.path)
            return nil
        }

        // Test seam intentionally sits after optimistic validation and before the final
        // locked validation/rename. Never move an external wait inside `epochLock`.
        preCommitBarrier()

        epochLock.lock()
        guard persistenceEpoch == epoch else {
            epochLock.unlock()
            _ = Darwin.unlink(stagedURL.path)
            return nil
        }
        let committed = PasteQueue.commitStaged(
            stagedURL, to: storeURL, log: log
        )
        if committed {
            persistedVersion = version
        }
        epochLock.unlock()
        return committed
    }

    private func stage(_ ids: [UUID]) -> URL? {
        let directory = storeURL.deletingLastPathComponent()
        if !directoryEnsured {
            do {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true
                )
                directoryEnsured = true
            } catch {
                log.error("queue staging write failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }

        let data: Data
        do {
            data = try encoder.encode(ids)
        } catch {
            log.error("queue staging write failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        let stagedURL = directory.appendingPathComponent(
            ".\(storeURL.lastPathComponent).\(UUID().uuidString).pending"
        )
        var fd = Darwin.open(stagedURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if fd < 0, errno == ENOENT {
            directoryEnsured = false
            do {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true
                )
                directoryEnsured = true
            } catch {
                log.error("queue staging write failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
            fd = Darwin.open(stagedURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else {
            let code = errno
            log.error("queue staging open failed: errno=\(code, privacy: .public)")
            return nil
        }

        var failureCode: Int32 = 0
        let wroteAll: Bool = data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written <= 0 {
                    if written < 0 && errno == EINTR { continue }
                    failureCode = written == 0 ? EIO : errno
                    return false
                }
                remaining -= written
                offset += written
            }
            return true
        }
        var synced = false
        if wroteAll {
            if Darwin.fsync(fd) == 0 {
                synced = true
            } else {
                failureCode = errno
            }
        }
        let closed = Darwin.close(fd) == 0
        if !closed, failureCode == 0 {
            failureCode = errno
        }
        guard wroteAll, synced, closed else {
            _ = Darwin.unlink(stagedURL.path)
            log.error("queue staging write failed: errno=\(failureCode, privacy: .public)")
            return nil
        }
        return stagedURL
    }

    private static func commitStaged(_ stagedURL: URL, to url: URL, log: Logger) -> Bool {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            _ = Darwin.unlink(stagedURL.path)
            log.error("queue atomic replace failed: canonical path is a directory")
            return false
        }
        if Darwin.rename(stagedURL.path, url.path) == 0 {
            return true
        }
        let code = errno
        _ = Darwin.unlink(stagedURL.path)
        log.error("queue atomic replace failed: errno=\(code, privacy: .public)")
        return false
    }
}
