import Compression
import CryptoKit
import Foundation
import os

/// The searchable body of one entry, plus its romanised forms.
///
/// `preview` only holds the first 400 collapsed characters, so anything copied out of a
/// document is unfindable by the part of it that matters. This is the rest of the text,
/// kept next to the payload in `search/<uuid>.txt` and mirrored in memory.
struct ClipSearchEntry: Codable, Equatable, Sendable {
    /// Plain text, capped at `ClipSearch.maxTextLength` characters.
    let text: String
    /// Mandarin pinyin with the syllable breaks removed — "剪贴板" becomes "jiantieban",
    /// which is what someone typing without pauses actually produces. Empty when the
    /// text holds no CJK.
    let pinyin: String
    /// First letter of every syllable: "jtb" for "剪贴板".
    let initials: String
}

/// A prepared query. Splitting once and reusing the terms keeps the per-record work in
/// the filter loop down to substring searches.
struct ClipSearchRequest: Sendable {
    var terms: [String]
    var kind: ClipKind?
    var pinnedOnly: Bool
    var query: ClipQuery?
    var cancellation: ClipSearchCancellationToken?

    init(terms: [String], kind: ClipKind? = nil, pinnedOnly: Bool) {
        self.terms = terms
        self.kind = kind
        self.pinnedOnly = pinnedOnly
        query = nil
        cancellation = nil
    }

    init(query: ClipQuery, cancellation: ClipSearchCancellationToken? = nil) {
        terms = query.highlightTerms
        kind = query.kinds.count == 1 ? query.kinds.first : nil
        pinnedOnly = query.pinned == true
        self.query = query
        self.cancellation = cancellation
    }
}

/// Records plus the text index, taken together on the main thread so the actual scan
/// can run anywhere. Both members are copy-on-write, so this costs two retains rather
/// than a copy of the whole history.
struct ClipSearchSnapshot: Sendable {
    var records: [ClipRecord]
    var index: [UUID: ClipSearchEntry]
    var invertedIndex: ClipSearchIndex?
    var queuedIDs: Set<UUID>

    init(
        records: [ClipRecord], index: [UUID: ClipSearchEntry],
        invertedIndex: ClipSearchIndex? = nil, queuedIDs: Set<UUID> = []
    ) {
        self.records = records
        self.index = index
        self.invertedIndex = invertedIndex
        self.queuedIDs = queuedIDs
    }
}

enum ClipSearchMatchKind: String, Codable, Equatable, Sendable {
    case exact, prefix, substring, phrase, source, pinyin, initials, fuzzy
}

struct ClipSearchMatchExplanation: Codable, Equatable, Sendable {
    var term: String
    var kind: ClipSearchMatchKind
    /// UTF-16 coordinates into the visible preview or indexed body. Nil for romanised
    /// and fuzzy evidence, where `matchedText` is the honest explanation.
    var utf16Range: NSRange?
    var matchedText: String?
}

struct ClipSearchOutcome: Sendable {
    var records: [ClipRecord]
    /// Echoed back so the view highlights exactly what this result set was filtered by,
    /// and not whatever has since been typed into the field.
    var terms: [String]
    /// Snippet of surrounding text for rows whose only hit is past the preview.
    var contexts: [UUID: String]
    var cancelled: Bool
    var matchExplanations: [UUID: [ClipSearchMatchExplanation]]

    init(
        records: [ClipRecord], terms: [String], contexts: [UUID: String],
        cancelled: Bool = false,
        matchExplanations: [UUID: [ClipSearchMatchExplanation]] = [:]
    ) {
        self.records = records
        self.terms = terms
        self.contexts = contexts
        self.cancelled = cancelled
        self.matchExplanations = matchExplanations
    }
}

final class ClipSearchCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func cancel() { lock.withLock { value = true } }
    var isCancelled: Bool { lock.withLock { value } }
}

/// A compact, versioned accelerator split by a stable UUID slot. Each segment is an
/// independent recovery and persistence unit: an edit rewrites one small authenticated
/// file, and damage to that file never makes a record or another segment disappear.
struct ClipSearchIndex: Sendable {
    static let formatVersion = 6
    static let segmentCount = 16
    static let maximumTokensPerDocument = 2_048
    static let maximumTokenLength = 128
    static let maximumResidentBytes = 256 * 1024 * 1024
    // Three-grams retain typo recall; five-grams stop high-cardinality identifiers whose
    // individual trigrams all occur elsewhere from becoming false candidates. Both are
    // strict q-gram lower-bound filters, so the second layer never weakens the verifier.
    // The combined 12KiB is charged to the same global resident budget.
    private static let gram3FilterByteCount = 4 * 1024
    private static let gram5FilterByteCount = 8 * 1024
    static let gramFilterByteCount = gram3FilterByteCount + gram5FilterByteCount
    private static let segmentMagic: (UInt8, UInt8, UInt8, UInt8) = (0x48, 0x59, 0x53, 0x49) // "HYSI"
    private static let segmentHeaderBytes = 24
    private static let segmentTrailerBytes = 8
    private static let maximumEncodedSegmentBytes = 64 * 1024 * 1024
    private static let maximumDocumentsPerSegment = 20_000

    /// Conservative per-entry charges for the runtime structures that hold the index
    /// together. Deliberately larger than the bare value widths: Swift's Dictionary and
    /// Set keep spare capacity, and undercharging here is what let the tombstone slack
    /// go unnoticed in the first place.
    static let gramSlotBytes = 24
    static let gramOffsetBytes = 64
    static let freeSlotBytes = 8
    static let documentIDBytes = 48
    /// What admitting one more document adds to `gramTableOverheadBytes`.
    static let perDocumentOverheadBytes = gramSlotBytes + gramOffsetBytes + documentIDBytes

    /// Headroom for the largest one-slot materialisation used by persistence and for a
    /// bounded build batch. Keeping it outside the steady-state capacity makes the
    /// advertised 256MiB ceiling apply to real transitions, not only the final counter.
    private static func transientReserve(for limit: Int) -> Int {
        min(16 * 1024 * 1024, max(64 * 1024, limit / 16))
    }

    private static let log = Logger(
        subsystem: Hyper.subsystem, category: "clipboard.search-index"
    )

    enum Failure: Error, Equatable {
        case malformed
        case unsupportedVersion(Int)
        case wrongSlot(expected: Int, actual: Int)
        case budgetExceeded
    }

    struct Document: Equatable, Sendable {
        var recordDigest: String
        var entryDigest: String
        /// SHA-256 hex digest of raw `entry.text`, persisted so warm/cold launches can
        /// reuse `pinyin` and `initials` without calling ICU `CFStringTransform`.
        var textDigest: String = ""
        var pinyin: String = ""
        var initials: String = ""
        var overflowed: Bool
        /// Includes the external `searchIndex` dictionary/key and all three String
        /// values. Persisting the charge makes a restored segment obey the same budget.
        var bodyResidentBytes: Int
        /// Fixed-size character 3-gram + 5-gram Bloom layer. Empty once packed into
        /// `GramTable` or `Segment.packedFilters`.
        var gramFilter: Data = Data()
    }

    struct Segment: Equatable, Sendable {
        var version = ClipSearchIndex.formatVersion
        var slot: Int
        var documents: [UUID: Document]
        /// Optional contiguous packed filter storage populated by `decodeSegment` so
        /// cold restore installs directly into `GramTable` without per-document `Data`
        /// heap allocations.
        var packedFilterIDs: [UUID] = []
        var packedFilters: Data = Data()

        var documentCount: Int { documents.count }

        func contains(recordID: UUID, recordDigest: String, entry: ClipSearchEntry) -> Bool {
            guard let document = documents[recordID] else { return false }
            return document.recordDigest == recordDigest
                && document.entryDigest == ClipSearchIndex.digest(entry)
        }
    }

    /// Resident filters are packed by slot. Five thousand individual `Data` allocations
    /// made the candidate pass pointer-chase ~40MiB and took 80–600ms in debug builds;
    /// the same bytes in one table are sequential and stay inside the identical budget.
    ///
    /// Slots are addressed through `offsets` and freed with a tombstone rather than by
    /// splicing the packed bytes. Locating a filter used to be a linear `firstIndex(of:)`
    /// over the slot's ids and removing one moved every later filter down by 12KiB — an
    /// O(segment) memmove for a single deleted row. Both are now O(1), and the stale
    /// bytes are reclaimed in one pass when a tenth of the table is tombstoned.
    private struct GramTable: Sendable {
        /// One entry per packed slot. `nil` marks a tombstone whose bytes are stale and
        /// which every reader skips.
        var ids: [UUID?]
        var offsets: [UUID: Int]
        var freeSlots: [Int]
        var bytes: Data

        init(ids: [UUID], bytes: Data) {
            self.ids = ids
            self.bytes = bytes
            var offsets: [UUID: Int] = [:]
            offsets.reserveCapacity(ids.count)
            for (offset, id) in ids.enumerated() { offsets[id] = offset }
            self.offsets = offsets
            freeSlots = []
        }

        var liveCount: Int { offsets.count }

        /// Tombstoned slots stay resident and are charged to the same budget as
        /// everything else, so the ceiling on wasted bytes is a real memory ceiling
        /// rather than an aesthetic one. A tenth of the table is the point where one
        /// repack is cheaper than carrying the slack.
        var shouldCompact: Bool {
            !freeSlots.isEmpty && freeSlots.count * 10 >= ids.count
        }

        /// Bytes this table holds that the per-document estimate does not describe:
        /// tombstoned filter slots, the slot array, the offset map and the free list.
        var overheadBytes: Int {
            let live = liveCount
            return max(0, bytes.count - live * ClipSearchIndex.gramFilterByteCount)
                + ids.count * ClipSearchIndex.gramSlotBytes
                + live * ClipSearchIndex.gramOffsetBytes
                + freeSlots.count * ClipSearchIndex.freeSlotBytes
        }
    }

    private(set) var segments: [Int: Segment]
    private var gramTables: [Int: GramTable]
    /// Maintained incrementally. Rebuilding it per search meant a `flatMap` plus a fresh
    /// 5,000-element Set on every keystroke, for a value that only changes when the
    /// index does.
    private(set) var documentIDs: Set<UUID> = []
    /// The part of the resident total that belongs to the packed filter tables and to
    /// this cached id set rather than to any one document. Tombstoning a slot leaves its
    /// 12KiB in memory while `estimate(document:)` stops charging for it, and the offset
    /// map, free list and `documentIDs` are pure additions on top of that. Both are
    /// tracked here and folded into `estimatedResidentBytes`, so the advertised ceiling
    /// stays a statement about real memory.
    private(set) var gramTableOverheadBytes: Int = 0
    private(set) var estimatedResidentBytes: Int
    private(set) var accountedBodyBytes: Int
    private(set) var peakBuildResidentBytes: Int
    private var residentLimit: Int

    static let empty = ClipSearchIndex(
        segments: [:], gramTables: [:], estimatedResidentBytes: 0, accountedBodyBytes: 0,
        peakBuildResidentBytes: 0,
        residentLimit: maximumResidentBytes - transientReserve(for: maximumResidentBytes)
    )

    /// Bytes the packed filter tables hold right now, tombstoned slots included.
    /// Exposed so the accounting can be checked against the thing it describes.
    var residentFilterByteCount: Int {
        gramTables.values.reduce(0) { $0 + $1.bytes.count }
    }

    var overflowDocumentCount: Int {
        segments.values.reduce(0) { total, segment in
            total + segment.documents.values.filter(\.overflowed).count
        }
    }

    static func slot(for id: UUID) -> Int {
        Int(id.uuid.0) % segmentCount
    }

    static func build(
        records: [ClipRecord], entries: [UUID: ClipSearchEntry],
        maximumResidentBytes residentLimit: Int = maximumResidentBytes
    ) -> ClipSearchIndex {
        let searchable = records.filter { entries[$0.id] != nil }
        let bodyBytes = searchable.reduce(0) { total, record in
            total + (entries[record.id].map(estimateBody(entry:)) ?? 0)
        }
        var index = ClipSearchIndex(
            segments: [:], gramTables: [:], estimatedResidentBytes: bodyBytes,
            accountedBodyBytes: bodyBytes, peakBuildResidentBytes: bodyBytes,
            residentLimit: {
                let hardLimit = max(0, min(residentLimit, maximumResidentBytes))
                return max(0, hardLimit - transientReserve(for: hardLimit))
            }()
        )
        // Reserve every searchable body first. Filters are generated directly into one
        // packed allocation per slot; constructing 5,000 standalone Data values and then
        // compacting them left ~60MiB of allocator pages resident after the build.
        let overflowStructuralBytes = 512 + gramFilterByteCount + 64
        var accepted: [ClipRecord] = []
        accepted.reserveCapacity(searchable.count)
        var acceptedStructureBytes = 0
        // Reserved separately from the document charge because it is `refreshGramOverhead`
        // that actually applies it below. Counting it in both places would charge every
        // admitted document's slot, offset and id-set bytes twice.
        var acceptedOverheadBytes = 0
        for record in searchable {
            guard index.estimatedResidentBytes + acceptedStructureBytes
                    + acceptedOverheadBytes + overflowStructuralBytes
                    + perDocumentOverheadBytes <= index.residentLimit
            else { break }
            accepted.append(record)
            acceptedStructureBytes += overflowStructuralBytes
            acceptedOverheadBytes += perDocumentOverheadBytes
        }
        let grouped = Dictionary(grouping: accepted, by: { Self.slot(for: $0.id) })
            .sorted { $0.key < $1.key }
        let resultLock = NSLock()
        var preparedSlots: [(Int, Segment, GramTable)] = []
        preparedSlots.reserveCapacity(grouped.count)
        DispatchQueue.concurrentPerform(iterations: grouped.count) { offset in
            autoreleasepool {
                let (slot, slotRecords) = grouped[offset]
                let prepared = Self.makePackedOverflowSegment(
                    slot: slot, records: slotRecords, entries: entries
                )
                resultLock.withLock { preparedSlots.append((slot, prepared.0, prepared.1)) }
            }
        }
        for (slot, segment, table) in preparedSlots.sorted(by: { $0.0 < $1.0 }) {
            index.segments[slot] = segment
            index.gramTables[slot] = table
            index.documentIDs.formUnion(segment.documents.keys)
        }
        index.estimatedResidentBytes += acceptedStructureBytes
        index.refreshGramOverhead()
        index.peakBuildResidentBytes = max(
            index.peakBuildResidentBytes,
            index.estimatedResidentBytes + Self.transientReserve(
                for: min(residentLimit, Self.maximumResidentBytes)
            )
        )
        return index
    }

    mutating func upsert(
        record: ClipRecord, entry: ClipSearchEntry,
        precomputedFilter: Data? = nil,
        precomputedEntryDigest: String? = nil,
        precomputedTextDigest: String? = nil
    ) {
        let slot = Self.slot(for: record.id)
        var segment = segments[slot] ?? Segment(slot: slot, documents: [:])
        if let previous = segment.documents.removeValue(forKey: record.id) {
            estimatedResidentBytes = max(
                0, estimatedResidentBytes - Self.estimate(document: previous)
            )
            accountedBodyBytes = max(0, accountedBodyBytes - previous.bodyResidentBytes)
        }
        let filter: Data
        if var precomputed = precomputedFilter, precomputed.count == Self.gramFilterByteCount {
            if let source = record.sourceName, !source.isEmpty {
                Self.addGrams(of: source, into: &precomputed)
            }
            filter = precomputed
        } else {
            filter = Self.makeGramFilter(
                preview: record.preview, sourceName: record.sourceName, entry: entry
            )
        }
        let document = Document(
            recordDigest: record.digest,
            entryDigest: precomputedEntryDigest ?? Self.digest(entry),
            textDigest: precomputedTextDigest ?? Self.textDigest(entry.text),
            pinyin: entry.pinyin,
            initials: entry.initials,
            overflowed: true,
            bodyResidentBytes: Self.estimateBody(entry: entry),
            gramFilter: Data()
        )
        let addedEstimate = Self.estimate(document: document)
        // The incremental slot, offset-map and id-set cost of admitting this document is
        // part of what it will occupy, so it belongs in the decision, not only in the
        // reconciliation afterwards.
        let structuralOverhead = Self.perDocumentOverheadBytes
        if estimatedResidentBytes + addedEstimate + structuralOverhead <= residentLimit {
            segment.documents[record.id] = document
            documentIDs.insert(record.id)
            setGramFilter(filter, for: record.id, slot: slot)
            estimatedResidentBytes += addedEstimate
            accountedBodyBytes += document.bodyResidentBytes
        } else {
            documentIDs.remove(record.id)
            removeGramFilter(for: record.id, slot: slot)
        }
        if segment.documents.isEmpty { segments[slot] = nil }
        else { segments[slot] = segment }
        refreshGramOverhead()
        peakBuildResidentBytes = max(peakBuildResidentBytes, estimatedResidentBytes)
    }

    @discardableResult
    mutating func remove(_ id: UUID) -> Bool {
        let slot = Self.slot(for: id)
        // Unconditional, and in this order, so "no filter slot and no cached id outlives
        // its document" is an invariant this function establishes on its own rather than
        // one that only holds on the path where a segment happened to exist.
        var removed = documentIDs.remove(id) != nil
        releaseGramSlot(for: id, slot: slot)
        defer {
            compactGramTableIfNeeded(in: slot)
            refreshGramOverhead()
        }
        guard var segment = segments[slot] else { return removed }
        if let document = segment.documents.removeValue(forKey: id) {
            removed = true
            estimatedResidentBytes = max(
                0, estimatedResidentBytes - Self.estimate(document: document)
            )
            accountedBodyBytes = max(0, accountedBodyBytes - document.bodyResidentBytes)
        }
        if segment.documents.isEmpty {
            segments[slot] = nil
        } else {
            segments[slot] = segment
        }
        return removed
    }

    /// Deleting a selection, a retention sweep and an application purge all hand over a
    /// whole set at once. Removing them together touches each affected segment's
    /// dictionaries once and repacks its filter table at most once. Returns only the
    /// slots that actually had at least one indexed document removed.
    @discardableResult
    mutating func remove(_ ids: Set<UUID>) -> Set<Int> {
        guard !ids.isEmpty else { return [] }
        var dirtySlots = Set<Int>()
        for (slot, group) in Dictionary(grouping: ids, by: Self.slot(for:)) {
            var slotChanged = false
            for id in group {
                if documentIDs.remove(id) != nil { slotChanged = true }
                releaseGramSlot(for: id, slot: slot)
            }
            defer { compactGramTableIfNeeded(in: slot) }
            guard var segment = segments[slot] else {
                if slotChanged { dirtySlots.insert(slot) }
                continue
            }
            for id in group {
                if let document = segment.documents.removeValue(forKey: id) {
                    slotChanged = true
                    estimatedResidentBytes = max(
                        0, estimatedResidentBytes - Self.estimate(document: document)
                    )
                    accountedBodyBytes = max(
                        0, accountedBodyBytes - document.bodyResidentBytes
                    )
                }
            }
            if segment.documents.isEmpty { segments[slot] = nil }
            else { segments[slot] = segment }
            if slotChanged { dirtySlots.insert(slot) }
        }
        refreshGramOverhead()
        return dirtySlots
    }

    /// "Nothing here" and "this slot is damaged" are different answers.
    ///
    /// They used to share a `nil`, and `encodedSegment(slot:)`'s `?? Segment(...)` turned
    /// the second one into an authentic, signed, *empty* segment on disk — silently
    /// deleting a populated slot's whole search index because its in-memory filter table
    /// had lost sync with its documents.
    private enum SegmentMaterialization {
        case empty
        case materialized(Segment)
        case inconsistent(reason: String)
    }

    func segment(slot: Int) -> Segment? {
        switch materializeSegment(slot: slot) {
        case .empty: return nil
        case .materialized(let segment): return segment
        case .inconsistent(let reason):
            Self.log.error(
                "search index slot \(slot, privacy: .public) is inconsistent: \(reason, privacy: .public)"
            )
            return nil
        }
    }

    private func materializeSegment(slot: Int) -> SegmentMaterialization {
        guard var segment = segments[slot] else {
            if gramTables[slot] != nil {
                return .inconsistent(reason: "orphan filter table has no segment")
            }
            return .empty
        }
        guard let table = gramTables[slot] else { return .materialized(segment) }
        guard table.bytes.count == table.ids.count * Self.gramFilterByteCount else {
            return .inconsistent(
                reason: "packed filter bytes \(table.bytes.count) do not cover "
                    + "\(table.ids.count) slots"
            )
        }
        for (offset, entry) in table.ids.enumerated() {
            guard let id = entry else { continue }
            guard var document = segment.documents[id] else {
                return .inconsistent(reason: "filter slot \(offset) has no document")
            }
            let start = offset * Self.gramFilterByteCount
            document.gramFilter = table.bytes.subdata(
                in: start..<(start + Self.gramFilterByteCount)
            )
            segment.documents[id] = document
        }
        return .materialized(segment)
    }

    private mutating func compactFilters(in slot: Int) {
        guard var segment = segments[slot] else {
            gramTables[slot] = nil
            return
        }
        let ids = segment.documents.keys.sorted(by: Self.uuidLessThan)
        var packed = Data()
        packed.reserveCapacity(ids.count * Self.gramFilterByteCount)
        for id in ids {
            guard var document = segment.documents[id],
                  document.gramFilter.count == Self.gramFilterByteCount
            else { return }
            packed.append(document.gramFilter)
            document.gramFilter.removeAll(keepingCapacity: false)
            segment.documents[id] = document
        }
        segments[slot] = segment
        gramTables[slot] = GramTable(ids: ids, bytes: packed)
    }

    private mutating func setGramFilter(_ filter: Data, for id: UUID, slot: Int) {
        guard filter.count == Self.gramFilterByteCount else { return }
        let width = Self.gramFilterByteCount
        var table = gramTables[slot] ?? GramTable(ids: [], bytes: Data())
        if let offset = table.offsets[id] {
            let start = offset * width
            table.bytes.replaceSubrange(start..<(start + width), with: filter)
        } else if let offset = table.freeSlots.popLast() {
            // Reuse a tombstone before growing: an edit-heavy history otherwise ratchets
            // the packed table upward and never gives the bytes back.
            table.ids[offset] = id
            table.offsets[id] = offset
            let start = offset * width
            table.bytes.replaceSubrange(start..<(start + width), with: filter)
        } else {
            table.offsets[id] = table.ids.count
            table.ids.append(id)
            table.bytes.append(filter)
        }
        gramTables[slot] = table
    }

    private mutating func removeGramFilter(for id: UUID, slot: Int) {
        releaseGramSlot(for: id, slot: slot)
        compactGramTableIfNeeded(in: slot)
    }

    /// Marks the slot free in O(1). The packed bytes are left in place; every reader
    /// walks `ids` and skips tombstones, so stale filter bits are never consulted.
    private mutating func releaseGramSlot(for id: UUID, slot: Int) {
        guard var table = gramTables[slot],
              let offset = table.offsets.removeValue(forKey: id) else { return }
        table.ids[offset] = nil
        table.freeSlots.append(offset)
        if table.offsets.isEmpty {
            gramTables[slot] = nil
            return
        }
        gramTables[slot] = table
    }

    /// Reconciles `gramTableOverheadBytes` with what the tables and the id set actually
    /// hold, and moves `estimatedResidentBytes` by the difference.
    ///
    /// A full recomputation rather than a delta: there are at most sixteen slots, so this
    /// is a sixteen-iteration loop over integers, and an accounting counter that can be
    /// re-derived from the structures it describes cannot drift out of sync with them.
    private mutating func refreshGramOverhead() {
        var updated = documentIDs.count * Self.documentIDBytes
        for table in gramTables.values { updated += table.overheadBytes }
        guard updated != gramTableOverheadBytes else { return }
        estimatedResidentBytes = max(
            0, estimatedResidentBytes - gramTableOverheadBytes + updated
        )
        gramTableOverheadBytes = updated
    }

    private mutating func compactGramTableIfNeeded(in slot: Int) {
        guard let table = gramTables[slot], table.shouldCompact else { return }
        let width = Self.gramFilterByteCount
        let source = table.bytes
        var packed = Data()
        packed.reserveCapacity(table.liveCount * width)
        var ids: [UUID?] = []
        ids.reserveCapacity(table.liveCount)
        var offsets: [UUID: Int] = [:]
        offsets.reserveCapacity(table.liveCount)
        for (offset, entry) in table.ids.enumerated() {
            guard let id = entry else { continue }
            let start = offset * width
            guard start + width <= source.count else { return }
            packed.append(source[start..<(start + width)])
            offsets[id] = ids.count
            ids.append(id)
        }
        var compacted = table
        compacted.ids = ids
        compacted.offsets = offsets
        compacted.freeSlots = []
        compacted.bytes = packed
        gramTables[slot] = compacted.offsets.isEmpty ? nil : compacted
    }

    func contains(record: ClipRecord, entry: ClipSearchEntry) -> Bool {
        segments[Self.slot(for: record.id)]?.contains(
            recordID: record.id, recordDigest: record.digest, entry: entry
        ) == true
    }

    mutating func replaceSegment(_ segment: Segment) throws {
        guard segment.version == Self.formatVersion else {
            throw Failure.unsupportedVersion(segment.version)
        }
        guard (0..<Self.segmentCount).contains(segment.slot) else { throw Failure.malformed }
        guard segment.documents.count <= Self.maximumDocumentsPerSegment else {
            throw Failure.budgetExceeded
        }
        if segment.packedFilterIDs.isEmpty {
            guard segment.packedFilters.isEmpty else { throw Failure.malformed }
        } else {
            guard segment.packedFilterIDs.count == segment.documents.count,
                  segment.packedFilters.count == segment.packedFilterIDs.count * Self.gramFilterByteCount,
                  Set(segment.packedFilterIDs).count == segment.documents.count,
                  segment.packedFilterIDs.allSatisfy({ segment.documents[$0] != nil })
            else { throw Failure.malformed }
        }
        var estimate = 0
        var incomingBody = 0
        for (id, document) in segment.documents {
            guard Self.slot(for: id) == segment.slot else { throw Failure.malformed }
            guard document.bodyResidentBytes >= 0 else { throw Failure.malformed }
            guard document.bodyResidentBytes <= residentLimit else { throw Failure.budgetExceeded }
            let (docEstimate, docOverflow) = document.bodyResidentBytes.addingReportingOverflow(
                Self.estimateStructure(document: document)
            )
            guard !docOverflow else { throw Failure.budgetExceeded }
            let (nextDocSum, sumOverflow) = estimate.addingReportingOverflow(docEstimate)
            guard !sumOverflow, nextDocSum <= residentLimit else { throw Failure.budgetExceeded }
            estimate = nextDocSum
            let (nextBody, bodyOverflow) = incomingBody.addingReportingOverflow(
                document.bodyResidentBytes
            )
            guard !bodyOverflow else { throw Failure.budgetExceeded }
            incomingBody = nextBody
        }
        let previous = segments[segment.slot]
        let previousEstimate = previous?.documents.values.reduce(0) {
            $0 + Self.estimate(document: $1)
        } ?? 0
        let previousBody = previous?.documents.values.reduce(0) {
            $0 + $1.bodyResidentBytes
        } ?? 0
        let previousLiveCount = previous?.documents.count ?? 0
        let overheadDelta = (segment.documents.count - previousLiveCount)
            * Self.perDocumentOverheadBytes
        let baseEstimated = max(0, estimatedResidentBytes - previousEstimate)
        let (nextEstimated, nextOverflow) = baseEstimated.addingReportingOverflow(estimate)
        guard !nextOverflow else { throw Failure.budgetExceeded }
        let (projectedResident, projectedOverflow) = nextEstimated
            .addingReportingOverflow(overheadDelta)
        guard !projectedOverflow, projectedResident <= residentLimit else {
            throw Failure.budgetExceeded
        }
        // All mutations happen past the last `throw`, so a rejected segment cannot
        // leave the cached id set or accounting counters out of sync.
        var stored = segment
        let packedIDs = stored.packedFilterIDs
        let packedBytes = stored.packedFilters
        stored.packedFilterIDs = []
        stored.packedFilters = Data()
        segments[segment.slot] = stored
        if let previous { documentIDs.subtract(previous.documents.keys) }
        documentIDs.formUnion(stored.documents.keys)
        estimatedResidentBytes = nextEstimated
        accountedBodyBytes = max(0, accountedBodyBytes - previousBody) + incomingBody
        if !packedIDs.isEmpty {
            gramTables[segment.slot] = GramTable(ids: packedIDs, bytes: packedBytes)
        } else if stored.documents.isEmpty {
            gramTables[segment.slot] = nil
        } else {
            compactFilters(in: segment.slot)
        }
        refreshGramOverhead()
        peakBuildResidentBytes = max(peakBuildResidentBytes, estimatedResidentBytes)
    }

    /// Encodes directly from `gramTables[slot]` without materializing 12KiB per-document
    /// `Data` copies. Throws rather than substituting an empty segment when the slot is
    /// inconsistent so callers skip the write and preserve what is already on disk.
    func encodedSegment(slot: Int) throws -> Data {
        guard let segment = segments[slot] else {
            if gramTables[slot] != nil {
                Self.log.error(
                    "refusing to persist slot \(slot, privacy: .public): orphan filter table has no segment"
                )
                throw Failure.malformed
            }
            return try Self.encodeBinarySegment(
                version: Self.formatVersion, slot: slot, documents: [:],
                packedFilterSource: nil
            )
        }
        if let table = gramTables[slot] {
            guard table.bytes.count == table.ids.count * Self.gramFilterByteCount,
                  table.liveCount == segment.documents.count
            else {
                Self.log.error(
                    "refusing to persist slot \(slot, privacy: .public): filter table size mismatch"
                )
                throw Failure.malformed
            }
            for (offset, entry) in table.ids.enumerated() {
                guard let id = entry else { continue }
                guard segment.documents[id] != nil, table.offsets[id] == offset else {
                    Self.log.error(
                        "refusing to persist slot \(slot, privacy: .public): filter slot \(offset) disagrees with documents"
                    )
                    throw Failure.malformed
                }
            }
            return try Self.encodeBinarySegment(
                version: segment.version, slot: slot, documents: segment.documents,
                packedFilterSource: (offsets: table.offsets, bytes: table.bytes)
            )
        }
        if segment.documents.isEmpty {
            return try Self.encodeBinarySegment(
                version: segment.version, slot: slot, documents: [:],
                packedFilterSource: nil
            )
        }
        return try Self.encodeBinarySegment(
            version: segment.version, slot: slot, documents: segment.documents,
            packedFilterSource: nil
        )
    }

    static func encodedSegment(_ segment: Segment) throws -> Data {
        if segment.packedFilterIDs.isEmpty {
            guard segment.packedFilters.isEmpty else { throw Failure.malformed }
        } else {
            guard segment.packedFilterIDs.count == segment.documents.count,
                  segment.packedFilters.count == segment.packedFilterIDs.count * gramFilterByteCount
            else { throw Failure.malformed }
            var offsets: [UUID: Int] = [:]
            offsets.reserveCapacity(segment.packedFilterIDs.count)
            for (offset, id) in segment.packedFilterIDs.enumerated() {
                guard segment.documents[id] != nil, offsets[id] == nil else {
                    throw Failure.malformed
                }
                offsets[id] = offset
            }
            return try encodeBinarySegment(
                version: segment.version, slot: segment.slot, documents: segment.documents,
                packedFilterSource: (offsets: offsets, bytes: segment.packedFilters)
            )
        }
        return try encodeBinarySegment(
            version: segment.version, slot: segment.slot, documents: segment.documents,
            packedFilterSource: nil
        )
    }

    private static func encodeBinarySegment(
        version: Int, slot: Int, documents: [UUID: Document],
        packedFilterSource: (offsets: [UUID: Int], bytes: Data)?
    ) throws -> Data {
        guard version >= 0, version <= Int(UInt32.max),
              slot >= 0, slot <= Int(UInt32.max)
        else { throw Failure.malformed }
        guard documents.count <= maximumDocumentsPerSegment else {
            throw Failure.budgetExceeded
        }

        let sortedIDs = documents.keys.sorted(by: uuidLessThan)
        var uncompressed = Data()
        if !sortedIDs.isEmpty {
            let estimatedDocSize = 16 + 2 + 64 + 2 + 64 + 2 + 64 + 4 + 4 + 1 + 8 + 4 + gramFilterByteCount
            uncompressed.reserveCapacity(sortedIDs.count * estimatedDocSize)
            func writeDoc(
                _ id: UUID, _ document: Document, _ filterPtr: UnsafeRawBufferPointer,
                into buffer: inout Data
            ) throws {
                let recordDigestCount = document.recordDigest.utf8.count
                let entryDigestCount = document.entryDigest.utf8.count
                let textDigestCount = document.textDigest.utf8.count
                let pinyinCount = document.pinyin.utf8.count
                let initialsCount = document.initials.utf8.count
                guard recordDigestCount > 0, recordDigestCount <= Int(UInt16.max),
                      entryDigestCount == 64,
                      textDigestCount == 0 || textDigestCount == 64,
                      pinyinCount <= ClipSearch.maxTextLength,
                      initialsCount <= ClipSearch.maxTextLength,
                      document.bodyResidentBytes >= 0,
                      filterPtr.count == gramFilterByteCount
                else { throw Failure.malformed }
                var rawUUID = id.uuid
                withUnsafeBytes(of: &rawUUID) { buffer.append(contentsOf: $0) }
                appendLE(UInt16(recordDigestCount), to: &buffer)
                appendUTF8(document.recordDigest, to: &buffer)
                appendLE(UInt16(entryDigestCount), to: &buffer)
                appendUTF8(document.entryDigest, to: &buffer)
                appendLE(UInt16(textDigestCount), to: &buffer)
                appendUTF8(document.textDigest, to: &buffer)
                appendLE(UInt32(pinyinCount), to: &buffer)
                appendUTF8(document.pinyin, to: &buffer)
                appendLE(UInt32(initialsCount), to: &buffer)
                appendUTF8(document.initials, to: &buffer)
                buffer.append(document.overflowed ? 1 : 0)
                appendLE(UInt64(document.bodyResidentBytes), to: &buffer)
                appendLE(UInt32(gramFilterByteCount), to: &buffer)
                if let base = filterPtr.baseAddress {
                    buffer.append(base.assumingMemoryBound(to: UInt8.self), count: filterPtr.count)
                }
            }

            if let packed = packedFilterSource {
                try packed.bytes.withUnsafeBytes { rawBuffer in
                    guard let base = rawBuffer.baseAddress else { throw Failure.malformed }
                    for id in sortedIDs {
                        guard let document = documents[id],
                              let offset = packed.offsets[id]
                        else { throw Failure.malformed }
                        let start = offset * gramFilterByteCount
                        guard start + gramFilterByteCount <= rawBuffer.count else {
                            throw Failure.malformed
                        }
                        let slice = UnsafeRawBufferPointer(
                            start: base.advanced(by: start), count: gramFilterByteCount
                        )
                        try writeDoc(id, document, slice, into: &uncompressed)
                    }
                }
            } else {
                for id in sortedIDs {
                    guard let document = documents[id],
                          document.gramFilter.count == gramFilterByteCount
                    else { throw Failure.malformed }
                    try document.gramFilter.withUnsafeBytes { slice in
                        try writeDoc(id, document, slice, into: &uncompressed)
                    }
                }
            }
        }
        guard uncompressed.count <= maximumEncodedSegmentBytes else {
            throw Failure.budgetExceeded
        }

        var flags: UInt32 = 0
        var compressedPayload: Data?
        if !uncompressed.isEmpty {
            var dest = Data(count: uncompressed.count)
            let compressedSize = uncompressed.withUnsafeBytes { srcRaw -> Int in
                dest.withUnsafeMutableBytes { dstRaw -> Int in
                    guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress,
                          let dstPtr = dstRaw.bindMemory(to: UInt8.self).baseAddress
                    else { return 0 }
                    return compression_encode_buffer(
                        dstPtr, dstRaw.count, srcPtr, srcRaw.count, nil, COMPRESSION_LZFSE
                    )
                }
            }
            if compressedSize > 0, compressedSize < uncompressed.count {
                dest.count = compressedSize
                compressedPayload = dest
                flags = 1
            }
        }

        let payload = compressedPayload ?? uncompressed
        var output = Data()
        output.reserveCapacity(segmentHeaderBytes + payload.count + segmentTrailerBytes)
        output.append(contentsOf: [segmentMagic.0, segmentMagic.1, segmentMagic.2, segmentMagic.3])
        appendLE(UInt32(version), to: &output)
        appendLE(UInt32(slot), to: &output)
        appendLE(UInt32(sortedIDs.count), to: &output)
        appendLE(UInt32(uncompressed.count), to: &output)
        appendLE(flags, to: &output)
        output.append(payload)
        let checksum = SHA256.hash(data: output)
        checksum.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                output.append(base.assumingMemoryBound(to: UInt8.self), count: segmentTrailerBytes)
            }
        }
        guard output.count <= maximumEncodedSegmentBytes else {
            throw Failure.budgetExceeded
        }
        return output
    }

    static func decodeSegment(_ data: Data, expectedSlot: Int) throws -> Segment {
        guard data.count <= maximumEncodedSegmentBytes else { throw Failure.budgetExceeded }
        guard data.count >= segmentHeaderBytes + segmentTrailerBytes else {
            throw Failure.malformed
        }
        let header: (version: Int, slot: Int, docCount: Int, uncompressedLen: Int, flags: UInt32) =
            try data.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                guard bytes[0] == segmentMagic.0, bytes[1] == segmentMagic.1,
                      bytes[2] == segmentMagic.2, bytes[3] == segmentMagic.3
                else { throw Failure.malformed }
                var reader = BinaryReader(bytes: bytes, offset: 4)
                let version = Int(try reader.readUInt32LE())
                guard version == formatVersion else {
                    throw Failure.unsupportedVersion(version)
                }
                let slot = Int(try reader.readUInt32LE())
                guard slot == expectedSlot else {
                    throw Failure.wrongSlot(expected: expectedSlot, actual: slot)
                }
                let docCount = Int(try reader.readUInt32LE())
                let uncompressedLen = Int(try reader.readUInt32LE())
                let flags = try reader.readUInt32LE()
                return (version, slot, docCount, uncompressedLen, flags)
            }

        // Verify trailing 8-byte SHA-256 integrity tag covering header + payload.
        let bodyCount = data.count - segmentTrailerBytes
        let expectedTag = SHA256.hash(data: data.prefix(bodyCount))
        let tagMatches = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            let actual = base.advanced(by: bodyCount)
            return expectedTag.withUnsafeBytes { tagRaw in
                guard let tagBase = tagRaw.baseAddress else { return false }
                return memcmp(actual, tagBase, segmentTrailerBytes) == 0
            }
        }
        guard tagMatches else { throw Failure.malformed }

        guard header.docCount <= maximumDocumentsPerSegment,
              header.uncompressedLen <= maximumEncodedSegmentBytes
        else { throw Failure.budgetExceeded }
        guard header.flags == 0 || header.flags == 1 else { throw Failure.malformed }

        if header.docCount == 0 {
            guard header.uncompressedLen == 0, header.flags == 0,
                  data.count == segmentHeaderBytes + segmentTrailerBytes
            else { throw Failure.malformed }
            return Segment(version: formatVersion, slot: expectedSlot, documents: [:])
        }

        let payloadLength = bodyCount - segmentHeaderBytes
        guard header.uncompressedLen > 0, payloadLength > 0,
              header.docCount <= header.uncompressedLen / gramFilterByteCount
        else {
            throw Failure.malformed
        }

        func parsePayload(_ payloadBytes: UnsafeBufferPointer<UInt8>) throws -> Segment {
            guard header.docCount <= maximumDocumentsPerSegment,
                  header.docCount <= payloadBytes.count / gramFilterByteCount
            else { throw Failure.malformed }
            var reader = BinaryReader(bytes: payloadBytes, offset: 0)
            var documents: [UUID: Document] = [:]
            documents.reserveCapacity(header.docCount)
            var packedIDs: [UUID] = []
            packedIDs.reserveCapacity(header.docCount)
            var packedFilters = Data(count: header.docCount * gramFilterByteCount)
            var estimate = 0

            try packedFilters.withUnsafeMutableBytes { dstRaw in
                guard let dstBase = dstRaw.baseAddress,
                      let srcBase = payloadBytes.baseAddress
                else { throw Failure.malformed }
                for index in 0..<header.docCount {
                    let id = try reader.readUUID()
                    guard Self.slot(for: id) == expectedSlot, documents[id] == nil else {
                        throw Failure.malformed
                    }
                    let recordDigestLen = Int(try reader.readUInt16LE())
                    guard recordDigestLen > 0, recordDigestLen <= 256 else {
                        throw Failure.malformed
                    }
                    let recordDigest = try reader.readUTF8String(byteCount: recordDigestLen)
                    let entryDigestLen = Int(try reader.readUInt16LE())
                    guard entryDigestLen == 64 else { throw Failure.malformed }
                    let entryDigest = try reader.readUTF8String(byteCount: entryDigestLen)
                    let textDigestLen = Int(try reader.readUInt16LE())
                    guard textDigestLen == 0 || textDigestLen == 64 else {
                        throw Failure.malformed
                    }
                    let textDigest = try reader.readUTF8String(byteCount: textDigestLen)
                    let pinyinLen = Int(try reader.readUInt32LE())
                    guard pinyinLen <= ClipSearch.maxTextLength else { throw Failure.malformed }
                    let pinyin = try reader.readUTF8String(byteCount: pinyinLen)
                    let initialsLen = Int(try reader.readUInt32LE())
                    guard initialsLen <= ClipSearch.maxTextLength else { throw Failure.malformed }
                    let initials = try reader.readUTF8String(byteCount: initialsLen)
                    let overflowByte = try reader.readUInt8()
                    guard overflowByte == 0 || overflowByte == 1 else { throw Failure.malformed }
                    let bodyRaw = try reader.readUInt64LE()
                    guard bodyRaw <= UInt64(maximumResidentBytes) else {
                        throw Failure.budgetExceeded
                    }
                    let bodyResidentBytes = Int(bodyRaw)
                    let filterLen = Int(try reader.readUInt32LE())
                    guard filterLen == gramFilterByteCount,
                          reader.offset + filterLen <= payloadBytes.count
                    else { throw Failure.malformed }

                    memcpy(
                        dstBase.advanced(by: index * gramFilterByteCount),
                        srcBase.advanced(by: reader.offset),
                        gramFilterByteCount
                    )
                    reader.offset += gramFilterByteCount

                    let document = Document(
                        recordDigest: recordDigest,
                        entryDigest: entryDigest,
                        textDigest: textDigest,
                        pinyin: pinyin,
                        initials: initials,
                        overflowed: overflowByte == 1,
                        bodyResidentBytes: bodyResidentBytes,
                        gramFilter: Data()
                    )
                    let (nextEstimate, overflowed) = estimate.addingReportingOverflow(
                        Self.estimate(document: document)
                    )
                    guard !overflowed, nextEstimate <= maximumResidentBytes else {
                        throw Failure.budgetExceeded
                    }
                    estimate = nextEstimate
                    documents[id] = document
                    packedIDs.append(id)
                }
            }
            guard reader.offset == payloadBytes.count else { throw Failure.malformed }
            return Segment(
                version: formatVersion,
                slot: expectedSlot,
                documents: documents,
                packedFilterIDs: packedIDs,
                packedFilters: packedFilters
            )
        }

        if header.flags == 0 {
            guard payloadLength == header.uncompressedLen else { throw Failure.malformed }
            return try data.withUnsafeBytes { raw in
                let all = raw.bindMemory(to: UInt8.self)
                let slice = UnsafeBufferPointer(
                    rebasing: all[segmentHeaderBytes..<(segmentHeaderBytes + header.uncompressedLen)]
                )
                return try parsePayload(slice)
            }
        }

        // Allocate `uncompressedLen + 1` so `compression_decode_buffer` distinguishes an
        // exact fit from an oversized stream that would truncate at `uncompressedLen`.
        var decompressed = Data(count: header.uncompressedLen + 1)
        let decodedSize = data.withUnsafeBytes { srcRaw -> Int in
            decompressed.withUnsafeMutableBytes { dstRaw -> Int in
                guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress,
                      let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_decode_buffer(
                    dstBase, dstRaw.count,
                    srcBase.advanced(by: segmentHeaderBytes), payloadLength,
                    nil, COMPRESSION_LZFSE
                )
            }
        }
        guard decodedSize == header.uncompressedLen else { throw Failure.malformed }
        return try decompressed.withUnsafeBytes { raw in
            let all = raw.bindMemory(to: UInt8.self)
            let slice = UnsafeBufferPointer(rebasing: all[0..<header.uncompressedLen])
            return try parsePayload(slice)
        }
    }

    private struct BinaryReader {
        let bytes: UnsafeBufferPointer<UInt8>
        var offset: Int

        mutating func readUInt8() throws -> UInt8 {
            guard offset < bytes.count else { throw Failure.malformed }
            let value = bytes[offset]
            offset += 1
            return value
        }

        mutating func readUInt16LE() throws -> UInt16 {
            guard offset + 2 <= bytes.count else { throw Failure.malformed }
            let value = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
            offset += 2
            return value
        }

        mutating func readUInt32LE() throws -> UInt32 {
            guard offset + 4 <= bytes.count else { throw Failure.malformed }
            let value = UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
            offset += 4
            return value
        }

        mutating func readUInt64LE() throws -> UInt64 {
            guard offset + 8 <= bytes.count else { throw Failure.malformed }
            var value: UInt64 = 0
            for index in 0..<8 {
                value |= UInt64(bytes[offset + index]) << UInt64(index * 8)
            }
            offset += 8
            return value
        }

        mutating func readUUID() throws -> UUID {
            guard offset + 16 <= bytes.count else { throw Failure.malformed }
            let i = offset
            offset += 16
            return UUID(uuid: (
                bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3],
                bytes[i + 4], bytes[i + 5], bytes[i + 6], bytes[i + 7],
                bytes[i + 8], bytes[i + 9], bytes[i + 10], bytes[i + 11],
                bytes[i + 12], bytes[i + 13], bytes[i + 14], bytes[i + 15]
            ))
        }

        mutating func readUTF8String(byteCount: Int) throws -> String {
            guard byteCount >= 0, offset + byteCount <= bytes.count else {
                throw Failure.malformed
            }
            if byteCount == 0 { return "" }
            let slice = UnsafeBufferPointer(rebasing: bytes[offset..<(offset + byteCount)])
            offset += byteCount
            guard let string = String(bytes: slice, encoding: .utf8) else {
                throw Failure.malformed
            }
            return string
        }
    }

    @inline(__always)
    private static func appendLE(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    @inline(__always)
    private static func appendLE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    @inline(__always)
    private static func appendLE(_ value: UInt64, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    @inline(__always)
    private static func appendUTF8(_ string: String, to data: inout Data) {
        guard !string.isEmpty else { return }
        let appended = string.utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            if let base = buffer.baseAddress {
                data.append(base, count: buffer.count)
            }
            return true
        }
        if appended == nil {
            data.append(contentsOf: string.utf8)
        }
    }

    @inline(__always)
    private static func uuidLessThan(_ lhs: UUID, _ rhs: UUID) -> Bool {
        var a = lhs.uuid
        var b = rhs.uuid
        return withUnsafeBytes(of: &a) { ab in
            withUnsafeBytes(of: &b) { bb in
                memcmp(ab.baseAddress!, bb.baseAddress!, 16) < 0
            }
        }
    }

    /// True when at least one lexical token of `term` produces a selective q-gram probe.
    /// Non-selective queries (short terms, CJK/punctuation, or high-edit-allowance terms)
    /// match every indexed document and can skip `candidates(for:)` altogether.
    static func hasSelectiveProbe(for term: String, fuzzy: Bool = true) -> Bool {
        let parts = lexicalTokens(in: term, limit: 32).values
        for part in parts {
            if GramProbe(term: part, fuzzy: fuzzy).isSelective { return true }
        }
        return false
    }

    func candidates(
        for term: String, fuzzy: Bool = true,
        cancellation: ClipSearchCancellationToken? = nil
    ) -> ClipSearchCandidateResult {
        if cancellation?.isCancelled == true {
            return ClipSearchCandidateResult(ids: [], cancelled: true)
        }
        let parts = Self.lexicalTokens(in: term, limit: 32).values
        // Punctuation-only terms cannot be represented in the lexical index. All ids are
        // therefore the only safe candidate set; the normal verifier remains decisive.
        guard !parts.isEmpty else {
            return ClipSearchCandidateResult(ids: documentIDs, cancelled: false)
        }
        var combined: Set<UUID>?
        for part in parts {
            if cancellation?.isCancelled == true {
                return ClipSearchCandidateResult(ids: [], cancelled: true)
            }
            let probe = GramProbe(term: part, fuzzy: fuzzy)
            guard probe.isSelective else { continue }
            var matches = Set<UUID>()
            // The fixed filter represents every token. A 5,000-document scan is ~40MiB
            // of compact sequential reads and never touches 160MiB of bodies.
            var visited = 0
            for slot in 0..<Self.segmentCount {
                guard let table = gramTables[slot] else { continue }
                table.bytes.withUnsafeBytes { rawBuffer in
                    let bytes = rawBuffer.bindMemory(to: UInt8.self)
                    for (offset, entry) in table.ids.enumerated() {
                        guard let id = entry else { continue }
                        visited += 1
                        if visited.isMultiple(of: 32), cancellation?.isCancelled == true {
                            return
                        }
                        let start = offset * Self.gramFilterByteCount
                        if probe.mightMatch(bytes, startingAt: start) { matches.insert(id) }
                    }
                }
                if cancellation?.isCancelled == true {
                    return ClipSearchCandidateResult(ids: [], cancelled: true)
                }
            }
            combined = combined.map { $0.intersection(matches) } ?? matches
            if combined?.isEmpty == true { break }
        }
        return ClipSearchCandidateResult(ids: combined ?? documentIDs, cancelled: false)
    }

    private static func makePackedOverflowSegment(
        slot: Int, records: [ClipRecord], entries: [UUID: ClipSearchEntry]
    ) -> (Segment, GramTable) {
        let ids = records.map(\.id)
        var packed = Data(count: records.count * gramFilterByteCount)
        var documents: [UUID: Document] = [:]
        documents.reserveCapacity(records.count)
        packed.withUnsafeMutableBytes { rawBuffer in
            let allBytes = rawBuffer.bindMemory(to: UInt8.self)
            for (offset, record) in records.enumerated() {
                guard let entry = entries[record.id] else { continue }
                let start = offset * gramFilterByteCount
                let filter = UnsafeMutableBufferPointer(
                    rebasing: allBytes[start..<(start + gramFilterByteCount)]
                )
                fillGramFilter(
                    preview: record.preview, sourceName: record.sourceName,
                    entry: entry, bytes: filter
                )
                documents[record.id] = Document(
                    recordDigest: record.digest,
                    entryDigest: digest(entry),
                    textDigest: textDigest(entry.text),
                    pinyin: entry.pinyin,
                    initials: entry.initials,
                    overflowed: true,
                    bodyResidentBytes: estimateBody(entry: entry),
                    gramFilter: Data()
                )
            }
        }
        return (
            Segment(slot: slot, documents: documents),
            GramTable(ids: ids, bytes: packed)
        )
    }

    static func makeGramFilter(
        preview: String, sourceName: String?, entry: ClipSearchEntry
    ) -> Data {
        var filter = Data(count: gramFilterByteCount)
        filter.withUnsafeMutableBytes { rawBuffer in
            fillGramFilter(
                preview: preview, sourceName: sourceName, entry: entry,
                bytes: rawBuffer.bindMemory(to: UInt8.self)
            )
        }
        return filter
    }

    static func addGrams(of source: String, into filter: inout Data) {
        guard filter.count == gramFilterByteCount, !source.isEmpty else { return }
        filter.withUnsafeMutableBytes { rawBuffer in
            addASCIIOrNormalizedGrams(source, into: rawBuffer.bindMemory(to: UInt8.self))
        }
    }

    private static func fillGramFilter(
        preview: String, sourceName: String?, entry: ClipSearchEntry,
        bytes: UnsafeMutableBufferPointer<UInt8>
    ) {
        if entry.text != preview {
            addASCIIOrNormalizedGrams(preview, into: bytes)
        }
        if let sourceName, !sourceName.isEmpty {
            addASCIIOrNormalizedGrams(sourceName, into: bytes)
        }
        addASCIIOrNormalizedGrams(entry.text, into: bytes)
        if !entry.pinyin.isEmpty { addASCIIOrNormalizedGrams(entry.pinyin, into: bytes) }
        if !entry.initials.isEmpty { addASCIIOrNormalizedGrams(entry.initials, into: bytes) }
    }

    @inline(__always)
    private static func addASCIIOrNormalizedGrams(
        _ source: String, into bytes: UnsafeMutableBufferPointer<UInt8>
    ) {
        @inline(__always)
        func feedBuffer(
            _ utf8: UnsafeBufferPointer<UInt8>, allowNonASCII: Bool
        ) -> Bool {
            var first: UInt8 = 0
            var second: UInt8 = 0
            var thirdBack: UInt8 = 0
            var fourthBack: UInt8 = 0
            var run = 0
            let count = utf8.count
            var index = 0
            while index < count {
                let raw = utf8[index]
                if raw >= 0x80 {
                    if allowNonASCII {
                        // GramProbe is strictly ASCII; non-ASCII bytes after normalisation
                        // cannot be queried and must not pollute Bloom bits.
                        run = 0
                        index += 1
                        continue
                    }
                    // Fast-skip UTF-8 sequences that never fold to ASCII alphanumerics:
                    // 3-byte CJK/punctuation/Kana (`0xE3...0xE9`) and Hangul
                    // (`0xEA 0xB0...0xBF`, `0xEB...0xEC`, `0xED 0x80...0x9F`), plus
                    // 4-byte emoji/supplementary planes (`0xF0...0xF4`). Fall back to ICU
                    // `normalise` for Latin/diacritic/fullwidth/compatibility lead bytes
                    // (`0xC2...0xE2`, `0xEA` < `0xB0`, `0xEE...0xEF`) and malformed UTF-8.
                    if raw >= 0xE3 && raw <= 0xED {
                        guard index + 2 < count else { return false }
                        let b1 = utf8[index + 1]
                        let b2 = utf8[index + 2]
                        guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return false }
                        if raw == 0xEA, b1 < 0xB0 { return false }
                        if raw == 0xED, b1 > 0x9F { return false }
                        run = 0
                        index += 3
                        continue
                    }
                    if raw >= 0xF0 && raw <= 0xF4 {
                        guard index + 3 < count else { return false }
                        let b1 = utf8[index + 1]
                        let b2 = utf8[index + 2]
                        let b3 = utf8[index + 3]
                        guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else {
                            return false
                        }
                        if raw == 0xF0, b1 < 0x90 { return false }
                        if raw == 0xF4, b1 > 0x8F { return false }
                        run = 0
                        index += 4
                        continue
                    }
                    return false
                }
                let byte = raw >= 65 && raw <= 90 ? raw + 32 : raw
                let lexical = (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57)
                if lexical {
                    if run >= 2 {
                        let bit = gram3Bit(first, second, byte)
                        bytes[bit >> 3] |= UInt8(1) << UInt8(bit & 7)
                    }
                    if run >= 4 {
                        let bit = gram5Bit(fourthBack, thirdBack, first, second, byte)
                        bytes[bit >> 3] |= UInt8(1) << UInt8(bit & 7)
                    }
                    fourthBack = thirdBack
                    thirdBack = first
                    first = second
                    second = byte
                    if run < 4 { run += 1 }
                } else {
                    run = 0
                }
                index += 1
            }
            return true
        }

        let completed: Bool
        if let fast = source.utf8.withContiguousStorageIfAvailable({
            feedBuffer($0, allowNonASCII: false)
        }) {
            completed = fast
        } else {
            var copy = source
            completed = copy.withUTF8 { feedBuffer($0, allowNonASCII: false) }
        }
        if !completed {
            let folded = normalise(source)
            if folded.utf8.withContiguousStorageIfAvailable({
                _ = feedBuffer($0, allowNonASCII: true)
            }) == nil {
                var copy = folded
                copy.withUTF8 { _ = feedBuffer($0, allowNonASCII: true) }
            }
        }
    }

    private static func gram3Bit(_ first: UInt8, _ second: UInt8, _ third: UInt8) -> Int {
        var value = UInt64(first) << 16 | UInt64(second) << 8 | UInt64(third)
        value ^= value >> 16
        value &*= 0x7FEB_352D
        value ^= value >> 15
        value &*= 0x846C_A68B
        value ^= value >> 16
        return Int(value & UInt64(gram3FilterByteCount * 8 - 1))
    }

    private static func gram5Bit(
        _ first: UInt8, _ second: UInt8, _ third: UInt8, _ fourth: UInt8, _ fifth: UInt8
    ) -> Int {
        var value: UInt64 = 1_469_598_103_934_665_603
        value = (value ^ UInt64(first)) &* 1_099_511_628_211
        value = (value ^ UInt64(second)) &* 1_099_511_628_211
        value = (value ^ UInt64(third)) &* 1_099_511_628_211
        value = (value ^ UInt64(fourth)) &* 1_099_511_628_211
        value = (value ^ UInt64(fifth)) &* 1_099_511_628_211
        value ^= value >> 32
        value &*= 0xD6E8_FEB8_6659_FD93
        value ^= value >> 32
        let local = Int(value & UInt64(gram5FilterByteCount * 8 - 1))
        return gram3FilterByteCount * 8 + local
    }

    private static func lexicalTokens(
        in source: String, limit: Int
    ) -> (values: [String], overflowed: Bool) {
        guard limit > 0 else { return ([], !source.isEmpty) }
        var result: [String] = []
        result.reserveCapacity(min(limit, 128))
        var seen: [UInt64: [[UInt8]]] = [:]
        seen.reserveCapacity(min(limit, 128))
        var current: [UInt8] = []
        current.reserveCapacity(24)
        var overflowed = false
        var currentWasTruncated = false
        func finish() {
            guard !current.isEmpty else { return }
            if currentWasTruncated { overflowed = true }
            // Avoid constructing a Swift String for every repeated word in a 32K body.
            // The hash only picks a bucket; byte equality still resolves collisions, so
            // this is an allocation optimisation rather than a correctness shortcut.
            var hash: UInt64 = 1_469_598_103_934_665_603
            for byte in current { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
            if seen[hash]?.contains(current) == true {
                current.removeAll(keepingCapacity: true)
                currentWasTruncated = false
                return
            }
            if result.count < limit {
                seen[hash, default: []].append(current)
                result.append(String(decoding: current, as: UTF8.self))
            } else {
                overflowed = true
            }
            current.removeAll(keepingCapacity: true)
            currentWasTruncated = false
        }
        for byte in source.utf8 {
            if byte >= 0x80 {
                return unicodeLexicalTokens(in: source, limit: limit)
            }
            let lower = byte >= 65 && byte <= 90 ? byte + 32 : byte
            if (lower >= 97 && lower <= 122) || (lower >= 48 && lower <= 57) {
                if current.count < maximumTokenLength { current.append(lower) }
                else { currentWasTruncated = true }
            } else {
                finish()
            }
        }
        finish()
        return (result, overflowed)
    }

    private static func unicodeLexicalTokens(
        in source: String, limit: Int
    ) -> (values: [String], overflowed: Bool) {
        var result = Set<String>()
        var current = ""
        var overflowed = false
        func finish() {
            guard !current.isEmpty else { return }
            if current.count > maximumTokenLength { overflowed = true }
            let token = normalise(String(current.prefix(maximumTokenLength)))
            if result.count < limit { result.insert(token) }
            else if !result.contains(token) { overflowed = true }
            current.removeAll(keepingCapacity: true)
        }
        for character in source {
            if character.isLetter || character.isNumber { current.append(character) }
            else { finish() }
        }
        finish()
        return (Array(result), overflowed)
    }

    static func normalise(_ value: String) -> String {
        var needsSlowPath = false
        let fastResult: String?? = value.utf8.withContiguousStorageIfAvailable { bytes -> String? in
            var hasUppercase = false
            for byte in bytes {
                if byte >= 0x80 { needsSlowPath = true; return nil }
                if byte >= 65 && byte <= 90 { hasUppercase = true }
            }
            if !hasUppercase { return value }
            var lowered = [UInt8](repeating: 0, count: bytes.count)
            for idx in 0..<bytes.count {
                let b = bytes[idx]
                lowered[idx] = (b >= 65 && b <= 90) ? b + 32 : b
            }
            return String(decoding: lowered, as: UTF8.self)
        }
        if !needsSlowPath, let result = fastResult ?? nil { return result }
        if !needsSlowPath, fastResult == nil {
            var allASCII = true
            var hasUppercase = false
            for byte in value.utf8 {
                if byte >= 0x80 { allASCII = false; break }
                if byte >= 65 && byte <= 90 { hasUppercase = true }
            }
            if allASCII {
                if !hasUppercase { return value }
                var lowered: [UInt8] = []
                lowered.reserveCapacity(value.utf8.count)
                for byte in value.utf8 {
                    lowered.append(byte >= 65 && byte <= 90 ? byte + 32 : byte)
                }
                return String(decoding: lowered, as: UTF8.self)
            }
        }
        return value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
    }

    private struct GramProbe {
        var bits3: [Int]
        var minimum3Hits: Int
        var bits5: [Int]
        var minimum5Hits: Int

        var isSelective: Bool { minimum3Hits > 0 || minimum5Hits > 0 }

        init(term: String, fuzzy: Bool) {
            let bytes = Array(term.utf8)
            if bytes.count >= 3, bytes.allSatisfy({ $0 < 0x80 }) {
                bits3 = (0...(bytes.count - 3)).map {
                    ClipSearchIndex.gram3Bit(bytes[$0], bytes[$0 + 1], bytes[$0 + 2])
                }
            } else {
                bits3 = []
            }
            if bytes.count >= 5, bytes.allSatisfy({ $0 < 0x80 }) {
                bits5 = (0...(bytes.count - 5)).map {
                    ClipSearchIndex.gram5Bit(
                        bytes[$0], bytes[$0 + 1], bytes[$0 + 2], bytes[$0 + 3],
                        bytes[$0 + 4]
                    )
                }
            } else {
                bits5 = []
            }
            let allowed = fuzzy ? ClipSearchIndex.fuzzyAllowance(for: term) : 0
            minimum3Hits = max(0, bits3.count - 3 * allowed)
            minimum5Hits = max(0, bits5.count - 5 * allowed)
        }

        func mightMatch(_ filter: Data) -> Bool {
            guard isSelective, filter.count == ClipSearchIndex.gramFilterByteCount else { return true }
            return filter.withUnsafeBytes {
                mightMatch($0.bindMemory(to: UInt8.self), startingAt: 0)
            }
        }

        func mightMatch(
            _ filter: UnsafeBufferPointer<UInt8>, startingAt start: Int
        ) -> Bool {
            guard isSelective,
                  start >= 0,
                  start + ClipSearchIndex.gramFilterByteCount <= filter.count
            else { return true }
            if minimum3Hits > 0,
               !hasMinimumHits(
                   bits3, minimum: minimum3Hits, in: filter, startingAt: start
               ) {
                return false
            }
            if minimum5Hits > 0,
               !hasMinimumHits(
                   bits5, minimum: minimum5Hits, in: filter, startingAt: start
               ) {
                return false
            }
            return true
        }

        private func hasMinimumHits(
            _ bits: [Int], minimum: Int, in filter: UnsafeBufferPointer<UInt8>,
            startingAt start: Int
        ) -> Bool {
            var hits = 0
            var remaining = bits.count
            for bit in bits {
                if filter[start + (bit >> 3)] & (UInt8(1) << UInt8(bit & 7)) != 0 {
                    hits += 1
                }
                remaining -= 1
                if hits + remaining < minimum { return false }
            }
            return hits >= minimum
        }
    }

    static func fuzzyAllowance(for term: String) -> Int {
        // Typos in natural-language words are useful. Fuzzing IDs, OTPs, URLs and build
        // numbers produces surprising multi-row matches and defeats exact overflow filters.
        guard term.allSatisfy(\.isLetter) else { return 0 }
        return term.count >= 8 ? 2 : (term.count >= 4 ? 1 : 0)
    }

    static func editDistance(_ left: String, _ right: String, limit: Int) -> Int {
        let a = Array(left), b = Array(right)
        var previous: [Int] = []
        var current: [Int] = []
        return editDistance(a, b, limit: limit, previous: &previous, current: &current)
    }

    static func editDistance<T: Equatable>(
        _ a: [T], _ b: [T], limit: Int,
        previous: inout [Int], current: inout [Int]
    ) -> Int {
        guard abs(a.count - b.count) <= limit else { return limit + 1 }
        let cols = b.count + 1
        if previous.count < cols { previous = Array(repeating: 0, count: cols) }
        if current.count < cols { current = Array(repeating: 0, count: cols) }
        for column in 0..<cols { previous[column] = column }
        for row in 0..<a.count {
            let value = a[row]
            current[0] = row + 1
            var rowMinimum = row + 1
            for column in 0..<b.count {
                let best = min(
                    previous[column + 1] + 1,
                    min(
                        current[column] + 1,
                        previous[column] + (value == b[column] ? 0 : 1)
                    )
                )
                current[column + 1] = best
                if best < rowMinimum { rowMinimum = best }
            }
            if rowMinimum > limit { return limit + 1 }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    @inline(__always)
    private static func feedUTF8(_ string: String, into hasher: inout SHA256) {
        let fed = string.utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buffer))
            return true
        }
        if fed == nil {
            var copy = string
            copy.withUTF8 { buffer in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(buffer))
            }
        }
    }

    static func digest(_ entry: ClipSearchEntry) -> String {
        var hasher = SHA256()
        var zero: UInt8 = 0
        feedUTF8(entry.text, into: &hasher)
        withUnsafeBytes(of: &zero) { hasher.update(bufferPointer: $0) }
        feedUTF8(entry.pinyin, into: &hasher)
        withUnsafeBytes(of: &zero) { hasher.update(bufferPointer: $0) }
        feedUTF8(entry.initials, into: &hasher)
        return ClipHex.string(hasher.finalize())
    }

    static func textDigest(_ text: String) -> String {
        var hasher = SHA256()
        feedUTF8(text, into: &hasher)
        return ClipHex.string(hasher.finalize())
    }

    private static func estimate(document: Document) -> Int {
        document.bodyResidentBytes + estimateStructure(document: document)
    }

    private static func estimateStructure(document: Document) -> Int {
        // Resident segments pack these bytes into `GramTable`; persisted/materialised
        // documents carry the same bytes individually. Charge the full fixed width in
        // both forms so compaction cannot make the accounting counter look smaller.
        512 + 64 + gramFilterByteCount
    }

    private static func estimateBody(entry: ClipSearchEntry) -> Int {
        384 + entry.text.utf8.count + entry.pinyin.utf8.count + entry.initials.utf8.count
    }

}

struct ClipSearchCandidateResult: Sendable {
    var ids: Set<UUID>
    var cancelled: Bool
}

enum ClipSearch {
    /// A copied file can be a whole book; indexing all of it would put the history's
    /// entire text in memory. 32KiB of UTF-8 is far past where anyone still recognises
    /// what they copied, and (unlike a character cap) bounds emoji/CJK bodies too.
    static let maxTextLength = 32 * 1024

    /// Romanising is linear in the input and only ever helps with the beginning of an
    /// entry, so it looks at a small window rather than the whole 32K.
    static let pinyinSourceLength = 2 * 1024

    // MARK: - Building

    static func makeEntry(text: String) -> ClipSearchEntry? {
        let capped: String
        if text.utf8.count <= maxTextLength {
            capped = text
        } else {
            let utf8 = text.utf8
            var cursor = utf8.index(utf8.startIndex, offsetBy: maxTextLength)
            // Back up over any UTF-8 continuation bytes (at most 3 bytes) to reach a
            // valid Unicode scalar boundary without exceeding `maxTextLength`.
            while cursor > utf8.startIndex, (utf8[cursor] & 0xC0) == 0x80 {
                cursor = utf8.index(before: cursor)
            }
            let end: String.Index
            if cursor == text.endIndex {
                end = cursor
            } else {
                // If `cursor` falls inside a multi-scalar grapheme cluster (e.g. ZWJ
                // emoji or CRLF), `index(before: index(after:))` snaps cleanly down to
                // the start of that grapheme cluster; if already on a boundary it stays.
                end = text.index(before: text.index(after: cursor))
            }
            capped = String(text[..<end])
        }
        guard !capped.isEmpty else { return nil }
        let romanised: (compact: String, initials: String)
        if let cjkPrefix = cjkPinyinPrefix(of: capped) {
            romanised = romanise(cjkPrefix)
        } else {
            romanised = ("", "")
        }
        return ClipSearchEntry(text: capped, pinyin: romanised.compact, initials: romanised.initials)
    }

    /// Returns the first `pinyinSourceLength` characters as an allocated `String` only
    /// when that prefix actually contains CJK scalars; pure-ASCII inputs pay zero copies.
    private static func cjkPinyinPrefix(of text: String) -> String? {
        let fastPureASCII = text.utf8.withContiguousStorageIfAvailable { bytes -> Bool in
            let limit = min(bytes.count, pinyinSourceLength)
            for idx in 0..<limit {
                let b = bytes[idx]
                // Any non-ASCII byte or CR (which pairs with LF as 1 Character) takes
                // the exact Character-slice check below.
                if b >= 0x80 || b == 0x0D { return false }
            }
            return true
        }
        if fastPureASCII == true { return nil }
        let prefix = text.prefix(pinyinSourceLength)
        guard prefix.unicodeScalars.contains(where: isCJK) else { return nil }
        return String(prefix)
    }

    /// Runs `CFStringTransform` twice: Mandarin-Latin produces tone marks, which nobody
    /// types, so a second pass strips them back down to plain ASCII.
    private static func romanise(_ text: String) -> (compact: String, initials: String) {
        let mutable = NSMutableString(string: text) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformMandarinLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)

        let transformed = mutable as String
        var compactBytes: [UInt8] = []
        compactBytes.reserveCapacity(transformed.utf8.count)
        var initialBytes: [UInt8] = []
        initialBytes.reserveCapacity(min(transformed.utf8.count, 128))
        var atSyllableStart = true
        for raw in transformed.utf8 {
            let byte = raw >= 65 && raw <= 90 ? raw + 32 : raw
            guard byte >= 97 && byte <= 122 else {
                atSyllableStart = true
                continue
            }
            if atSyllableStart {
                initialBytes.append(byte)
                atSyllableStart = false
            }
            compactBytes.append(byte)
        }
        return (
            String(decoding: compactBytes, as: UTF8.self),
            String(decoding: initialBytes, as: UTF8.self)
        )
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF,  // extension A
             0x4E00...0x9FFF,  // unified
             0xF900...0xFAFF,  // compatibility
             0x20000...0x2FA1F:  // extensions B and beyond
            return true
        default:
            return false
        }
    }

    // MARK: - Query

    /// Whitespace-separated words, matched with AND. Typing more never widens the
    /// result set, which is the behaviour that makes narrowing down feel predictable.
    static func terms(from query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
    }

    private static func foldedASCIINeedle(_ needle: String) -> [UInt8]? {
        guard !needle.isEmpty else { return nil }
        var folded: [UInt8] = []
        folded.reserveCapacity(needle.utf8.count)
        for byte in needle.utf8 {
            guard byte < 0x80 else { return nil }
            folded.append(byte >= 65 && byte <= 90 ? byte + 32 : byte)
        }
        return folded
    }

    /// The one comparison every search path uses: case- and accent-insensitive, so
    /// "cafe" finds "Café" and a query never has to match the exact keystrokes.
    static func firstRange(of needle: String, in haystack: String) -> Range<String.Index>? {
        firstRange(of: needle, foldedASCII: foldedASCIINeedle(needle), in: haystack)
    }

    private static func firstRange(
        of needle: String, foldedASCII: [UInt8]?, in haystack: String
    ) -> Range<String.Index>? {
        // Clipboard bodies are overwhelmingly ASCII code, URLs and identifiers. ICU's
        // case+diacritic search costs several milliseconds per 32KiB false candidate.
        // Scan contiguous UTF-8 directly when both sides are ASCII, folding A-Z inline;
        // any non-ASCII byte falls through to the exact Unicode-aware implementation.
        if let foldedNeedle = foldedASCII, !foldedNeedle.isEmpty {
            var offsets: (Int, Int)?
            var fullyASCII = true
            let contiguous = haystack.utf8.withContiguousStorageIfAvailable { bytes in
                guard bytes.count >= foldedNeedle.count else {
                    for byte in bytes where byte >= 0x80 { fullyASCII = false; return }
                    return
                }
                let lastStart = bytes.count - foldedNeedle.count
                let targetFirst = foldedNeedle[0]
                for start in 0...lastStart {
                    let first = bytes[start]
                    if first >= 0x80 { fullyASCII = false; return }
                    let foldedFirst = first >= 65 && first <= 90 ? first + 32 : first
                    guard foldedFirst == targetFirst else { continue }
                    var matched = true
                    for offset in 1..<foldedNeedle.count {
                        let value = bytes[start + offset]
                        if value >= 0x80 { fullyASCII = false; return }
                        let folded = value >= 65 && value <= 90 ? value + 32 : value
                        if folded != foldedNeedle[offset] { matched = false; break }
                    }
                    if matched {
                        let end = start + foldedNeedle.count
                        if (start > 0 && bytes[start] == 0x0A && bytes[start - 1] == 0x0D)
                            || (end < bytes.count
                                && (bytes[end] >= 0x80
                                    || (bytes[end] == 0x0A && bytes[end - 1] == 0x0D))) {
                            fullyASCII = false
                            return
                        }
                        offsets = (start, end)
                        return
                    }
                }
                // `0...lastStart` were already checked for `< 0x80` on every iteration;
                // only the final `foldedNeedle.count - 1` trailing bytes remain unchecked.
                for tail in (lastStart + 1)..<bytes.count {
                    if bytes[tail] >= 0x80 { fullyASCII = false; return }
                }
            } != nil
            if contiguous, let offsets {
                let lower = haystack.utf8.index(
                    haystack.utf8.startIndex, offsetBy: offsets.0
                )
                let upper = haystack.utf8.index(
                    haystack.utf8.startIndex, offsetBy: offsets.1
                )
                return lower..<upper
            }
            if contiguous, fullyASCII { return nil }
        }
        return haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive])
    }

    static func contains(_ haystack: String, _ needle: String) -> Bool {
        firstRange(of: needle, in: haystack) != nil
    }

    /// Pinyin only makes sense for a query that could *be* pinyin. Without this, "png"
    /// would run a pinyin comparison against every CJK entry in the history.
    private static func isLatinOnly(_ term: String) -> Bool {
        guard !term.isEmpty else { return false }
        return term.utf8.allSatisfy { $0 >= 97 && $0 <= 122 }
    }

    static func matches(record: ClipRecord, entry: ClipSearchEntry?, terms: [String]) -> Bool {
        for term in terms {
            if contains(record.preview, term) { continue }
            if let source = record.sourceName, contains(source, term) { continue }
            if let entry {
                if contains(entry.text, term) { continue }
                if isLatinOnly(term) {
                    if !entry.pinyin.isEmpty, entry.pinyin.contains(term) { continue }
                    if !entry.initials.isEmpty, entry.initials.contains(term) { continue }
                }
            }
            return false
        }
        return true
    }

    // MARK: - Running

    static func run(_ request: ClipSearchRequest, in snapshot: ClipSearchSnapshot) -> ClipSearchOutcome {
        if let query = request.query {
            return runAdvanced(query, request: request, snapshot: snapshot)
        }
        var result = snapshot.records
        if request.pinnedOnly { result = result.filter(\.pinned) }
        if let kind = request.kind { result = result.filter { $0.kind == kind } }

        guard !request.terms.isEmpty else {
            return ClipSearchOutcome(records: result, terms: [], contexts: [:])
        }

        var contexts: [UUID: String] = [:]
        result = result.filter { record in
            let entry = snapshot.index[record.id]
            guard matches(record: record, entry: entry, terms: request.terms) else { return false }
            // A hit buried past the preview is invisible in the row — the label would
            // show text with nothing highlighted in it and look like a false positive.
            // Carrying a snippet lets the row explain why it is in the list.
            // The hit's position is found once and handed to `context`, rather than
            // scanning the same 32K of text a second time to answer where it was.
            if let entry,
               let hidden = request.terms.first(where: { !contains(record.preview, $0) }),
               let hit = firstRange(of: hidden, in: entry.text),
               let snippet = context(in: entry.text, around: hit) {
                contexts[record.id] = snippet
            }
            return true
        }
        return ClipSearchOutcome(records: result, terms: request.terms, contexts: contexts)
    }

    private struct RankedRecord {
        var record: ClipRecord
        var score: Int
        var originalIndex: Int
    }

    private struct Relevance {
        var score: Int
        var explanations: [ClipSearchMatchExplanation]
        /// Match range in `entry.text` for the first positive term that did not appear
        /// in `record.preview`, avoiding a second 32KiB scan for context snippets.
        var hiddenContextRange: Range<String.Index>?
    }

    private struct MatchResult {
        var score: Int
        var explanation: ClipSearchMatchExplanation
        var matchedInPreview: Bool
        var entryRange: Range<String.Index>?
        /// True when `entry.text` was already confirmed not to contain a literal match.
        var checkedEntryLiteral: Bool
    }

    /// One query term plus all per-query derived matching state, computed once per
    /// search instead of once per candidate record.
    private struct PreparedTerm {
        let term: ClipQueryTerm
        let normalized: String
        let asciiNeedle: [UInt8]?
        let isLatinOnly: Bool
        let fuzzyQueryToken: String?
        let fuzzyQueryASCII: [UInt8]?
        let fuzzyQueryChars: [Character]
        let fuzzyAllowance: Int

        init(term: ClipQueryTerm) {
            self.term = term
            let normalized = ClipSearchIndex.normalise(term.value)
            self.normalized = normalized
            self.asciiNeedle = ClipSearch.foldedASCIINeedle(term.value)
            self.isLatinOnly = ClipSearch.isLatinOnly(normalized)
            let tokens = ClipSearch.lexicalTerms(normalized)
            if tokens.count == 1 {
                let token = tokens[0]
                let allowed = ClipSearchIndex.fuzzyAllowance(for: token)
                if allowed > 0 {
                    self.fuzzyQueryToken = token
                    self.fuzzyQueryASCII = ClipSearch.foldedASCIINeedle(token)
                    self.fuzzyQueryChars = Array(token)
                    self.fuzzyAllowance = allowed
                    return
                }
            }
            self.fuzzyQueryToken = nil
            self.fuzzyQueryASCII = nil
            self.fuzzyQueryChars = []
            self.fuzzyAllowance = 0
        }
    }

    private struct PreparedAppTerm {
        let term: ClipQueryTerm
        let asciiNeedle: [UInt8]?
    }

    /// Per-record folded body cache, populated lazily only when a Unicode fuzzy scan
    /// actually needs it. Literal preview/source/body checks never allocate ICU folds.
    private struct NormalizedRecord {
        let record: ClipRecord
        let entry: ClipSearchEntry?
        private var entryTextCache: String?

        init(record: ClipRecord, entry: ClipSearchEntry?) {
            self.record = record
            self.entry = entry
        }

        mutating func entryText() -> String? {
            guard let entry else { return nil }
            if let entryTextCache { return entryTextCache }
            let value = ClipSearchIndex.normalise(entry.text)
            entryTextCache = value
            return value
        }
    }

    private static func runAdvanced(
        _ query: ClipQuery, request: ClipSearchRequest, snapshot: ClipSearchSnapshot
    ) -> ClipSearchOutcome {
        if request.cancellation?.isCancelled == true {
            return ClipSearchOutcome(records: [], terms: query.highlightTerms, contexts: [:], cancelled: true)
        }
        if query.isEmpty {
            return ClipSearchOutcome(records: snapshot.records, terms: [], contexts: [:])
        }

        var candidateIDs: Set<UUID>?
        if let inverted = snapshot.invertedIndex {
            // Built at most once, and only for a query that has a selective q-gram probe.
            var unrepresented: Set<UUID>?
            for term in query.textTerms where !term.negated {
                guard ClipSearchIndex.hasSelectiveProbe(for: term.value) else { continue }
                let result = inverted.candidates(
                    for: term.value, cancellation: request.cancellation
                )
                if result.cancelled {
                    return ClipSearchOutcome(
                        records: [], terms: query.highlightTerms, contexts: [:], cancelled: true
                    )
                }
                var candidates = result.ids
                // A pathological corpus can consume the body budget before even the
                // minimal overflow marker fits. Those ids remain verifier fallbacks.
                let missing: Set<UUID>
                if let unrepresented {
                    missing = unrepresented
                } else {
                    let known = inverted.documentIDs
                    var collected = Set<UUID>()
                    for record in snapshot.records where !known.contains(record.id) {
                        collected.insert(record.id)
                    }
                    unrepresented = collected
                    missing = collected
                }
                candidates.formUnion(missing)
                candidateIDs = candidateIDs.map { $0.intersection(candidates) } ?? candidates
                if candidateIDs?.isEmpty == true { break }
            }
        }

        let preparedTerms = query.textTerms.map(PreparedTerm.init)
        let preparedAppTerms = query.appTerms.map {
            PreparedAppTerm(term: $0, asciiNeedle: foldedASCIINeedle($0.value))
        }

        var ranked: [RankedRecord] = []
        ranked.reserveCapacity(candidateIDs?.count ?? snapshot.records.count)
        var contexts: [UUID: String] = [:]
        var explanations: [UUID: [ClipSearchMatchExplanation]] = [:]
        var dpPrev: [Int] = []
        var dpCurr: [Int] = []
        var tokenBytes: [UInt8] = []
        tokenBytes.reserveCapacity(64)

        for (originalIndex, record) in snapshot.records.enumerated() {
            if originalIndex.isMultiple(of: 64), request.cancellation?.isCancelled == true {
                return ClipSearchOutcome(
                    records: [], terms: query.highlightTerms, contexts: [:], cancelled: true
                )
            }
            if let candidateIDs, !candidateIDs.contains(record.id) { continue }
            guard metadataMatches(
                record, query: query, appTerms: preparedAppTerms, queuedIDs: snapshot.queuedIDs
            ) else { continue }
            let entry = snapshot.index[record.id]
            let outcome = relevance(
                record: record, entry: entry, appTerms: preparedAppTerms,
                textTerms: preparedTerms, cancellation: request.cancellation,
                dpPrev: &dpPrev, dpCurr: &dpCurr, tokenBytes: &tokenBytes
            )
            if outcome.cancelled {
                return ClipSearchOutcome(
                    records: [], terms: query.highlightTerms, contexts: [:], cancelled: true
                )
            }
            guard let relevance = outcome.value else { continue }
            ranked.append(RankedRecord(
                record: record, score: relevance.score, originalIndex: originalIndex
            ))
            if !relevance.explanations.isEmpty { explanations[record.id] = relevance.explanations }

            if let entry,
               let hit = relevance.hiddenContextRange,
               let snippet = context(in: entry.text, around: hit) {
                contexts[record.id] = snippet
            }
        }

        if query.hasPositiveTextTerm || !query.appTerms.isEmpty {
            ranked.sort {
                if $0.score != $1.score { return $0.score > $1.score }
                if $0.record.createdAt != $1.record.createdAt {
                    return $0.record.createdAt > $1.record.createdAt
                }
                return $0.originalIndex < $1.originalIndex
            }
        }
        return ClipSearchOutcome(
            records: ranked.map(\.record), terms: query.highlightTerms,
            contexts: contexts, matchExplanations: explanations
        )
    }

    private static func metadataMatches(
        _ record: ClipRecord, query: ClipQuery, appTerms: [PreparedAppTerm],
        queuedIDs: Set<UUID>
    ) -> Bool {
        if !query.kinds.isEmpty, !query.kinds.contains(record.kind) { return false }
        if query.excludedKinds.contains(record.kind) { return false }
        if let before = query.before, record.createdAt >= before { return false }
        if let after = query.after, record.createdAt < after { return false }
        if let pinned = query.pinned, record.pinned != pinned { return false }
        if let queued = query.queued, queuedIDs.contains(record.id) != queued { return false }

        let source = record.sourceName ?? ""
        for prepared in appTerms {
            let hit = firstRange(
                of: prepared.term.value, foldedASCII: prepared.asciiNeedle, in: source
            ) != nil
            if hit == prepared.term.negated { return false }
        }
        return true
    }

    private static func relevance(
        record: ClipRecord, entry: ClipSearchEntry?, appTerms: [PreparedAppTerm],
        textTerms: [PreparedTerm], cancellation: ClipSearchCancellationToken?,
        dpPrev: inout [Int], dpCurr: inout [Int], tokenBytes: inout [UInt8]
    ) -> (value: Relevance?, cancelled: Bool) {
        var score = 0
        var explanations: [ClipSearchMatchExplanation] = []
        var normalized = NormalizedRecord(record: record, entry: entry)
        var capturedFirstHiddenTerm = false
        var hiddenContextRange: Range<String.Index>?

        for prepared in textTerms {
            let term = prepared.term
            let matched = matchQuality(
                normalized: &normalized, prepared: prepared,
                cancellation: cancellation,
                dpPrev: &dpPrev, dpCurr: &dpCurr, tokenBytes: &tokenBytes
            )
            if matched.cancelled { return (nil, true) }
            if term.negated {
                if matched.result != nil { return (nil, false) }
            } else {
                guard var match = matched.result else { return (nil, false) }
                if term.phrase { match.explanation.kind = .phrase }
                score += match.score + (term.phrase ? 25 : 0)
                explanations.append(match.explanation)
                if !capturedFirstHiddenTerm, !match.matchedInPreview {
                    capturedFirstHiddenTerm = true
                    if let range = match.entryRange {
                        hiddenContextRange = range
                    } else if !match.checkedEntryLiteral, let entry {
                        hiddenContextRange = firstRange(
                            of: term.value, foldedASCII: prepared.asciiNeedle, in: entry.text
                        )
                    }
                }
            }
        }
        for prepared in appTerms where !prepared.term.negated {
            if let source = record.sourceName,
               let range = firstRange(
                   of: prepared.term.value, foldedASCII: prepared.asciiNeedle, in: source
               ) {
                score += 35
                explanations.append(ClipSearchMatchExplanation(
                    term: prepared.term.value, kind: .source,
                    utf16Range: NSRange(range, in: source), matchedText: source
                ))
            }
        }
        if record.pinned { score += 2 }
        return (
            Relevance(
                score: score, explanations: explanations,
                hiddenContextRange: hiddenContextRange
            ),
            false
        )
    }

    private static func matchQuality(
        normalized: inout NormalizedRecord, prepared: PreparedTerm,
        cancellation: ClipSearchCancellationToken?,
        dpPrev: inout [Int], dpCurr: inout [Int], tokenBytes: inout [UInt8]
    ) -> (result: MatchResult?, cancelled: Bool) {
        let record = normalized.record
        let entry = normalized.entry
        let term = prepared.term.value

        if let range = firstRange(of: term, foldedASCII: prepared.asciiNeedle, in: record.preview) {
            let score: Int
            let kind: ClipSearchMatchKind
            if range.lowerBound == record.preview.startIndex {
                if range.upperBound == record.preview.endIndex {
                    score = 160
                    kind = .exact
                } else {
                    score = 135
                    kind = .prefix
                }
            } else {
                score = 120
                kind = .substring
            }
            return (
                MatchResult(
                    score: score,
                    explanation: ClipSearchMatchExplanation(
                        term: term, kind: kind,
                        utf16Range: NSRange(range, in: record.preview),
                        matchedText: String(record.preview[range])
                    ),
                    matchedInPreview: true,
                    entryRange: nil,
                    checkedEntryLiteral: false
                ),
                false
            )
        }

        if let original = record.sourceName, !original.isEmpty,
           let range = firstRange(of: term, foldedASCII: prepared.asciiNeedle, in: original) {
            return (
                MatchResult(
                    score: 100,
                    explanation: ClipSearchMatchExplanation(
                        term: term, kind: .source,
                        utf16Range: NSRange(range, in: original),
                        matchedText: String(original[range])
                    ),
                    matchedInPreview: false,
                    entryRange: nil,
                    checkedEntryLiteral: false
                ),
                false
            )
        }

        guard let entry else { return (nil, false) }

        // If `entry.text` shares storage or matches `record.preview`, we already know
        // `firstRange` returned nil above and can skip rescanning it.
        if entry.text != record.preview,
           let range = firstRange(of: term, foldedASCII: prepared.asciiNeedle, in: entry.text) {
            return (
                MatchResult(
                    score: 90,
                    explanation: ClipSearchMatchExplanation(
                        term: term, kind: .substring,
                        utf16Range: NSRange(range, in: entry.text),
                        matchedText: String(entry.text[range])
                    ),
                    matchedInPreview: false,
                    entryRange: range,
                    checkedEntryLiteral: true
                ),
                false
            )
        }

        if prepared.isLatinOnly {
            if !entry.pinyin.isEmpty, entry.pinyin.contains(prepared.normalized) {
                return (
                    MatchResult(
                        score: 82,
                        explanation: ClipSearchMatchExplanation(
                            term: term, kind: .pinyin, utf16Range: nil,
                            matchedText: entry.pinyin
                        ),
                        matchedInPreview: false,
                        entryRange: nil,
                        checkedEntryLiteral: true
                    ),
                    false
                )
            }
            if !entry.initials.isEmpty, entry.initials.contains(prepared.normalized) {
                return (
                    MatchResult(
                        score: 78,
                        explanation: ClipSearchMatchExplanation(
                            term: term, kind: .initials, utf16Range: nil,
                            matchedText: entry.initials
                        ),
                        matchedInPreview: false,
                        entryRange: nil,
                        checkedEntryLiteral: true
                    ),
                    false
                )
            }
        }

        let allowed = prepared.fuzzyAllowance
        guard allowed > 0, prepared.fuzzyQueryToken != nil else { return (nil, false) }

        if let queryASCII = prepared.fuzzyQueryASCII {
            let asciiOutcome = streamASCIIFuzzyMatch(
                in: entry.text, queryASCII: queryASCII, allowed: allowed,
                cancellation: cancellation,
                dpPrev: &dpPrev, dpCurr: &dpCurr, tokenBytes: &tokenBytes
            )
            switch asciiOutcome {
            case .cancelled:
                return (nil, true)
            case .matched(let matchedText):
                return (
                    MatchResult(
                        score: 55,
                        explanation: ClipSearchMatchExplanation(
                            term: term, kind: .fuzzy, utf16Range: nil,
                            matchedText: matchedText
                        ),
                        matchedInPreview: false,
                        entryRange: nil,
                        checkedEntryLiteral: true
                    ),
                    false
                )
            case .noMatch:
                return (nil, false)
            case .needsUnicode:
                break
            }
        }

        guard let normalizedText = normalized.entryText() else { return (nil, false) }
        let unicodeOutcome = streamUnicodeFuzzyMatch(
            in: normalizedText, queryChars: prepared.fuzzyQueryChars, allowed: allowed,
            cancellation: cancellation, dpPrev: &dpPrev, dpCurr: &dpCurr
        )
        switch unicodeOutcome {
        case .cancelled:
            return (nil, true)
        case .matched(let matchedText):
            return (
                MatchResult(
                    score: 55,
                    explanation: ClipSearchMatchExplanation(
                        term: term, kind: .fuzzy, utf16Range: nil,
                        matchedText: matchedText
                    ),
                    matchedInPreview: false,
                    entryRange: nil,
                    checkedEntryLiteral: true
                ),
                false
            )
        case .noMatch, .needsUnicode:
            return (nil, false)
        }
    }

    private enum FuzzyScanOutcome {
        case matched(String)
        case noMatch
        case needsUnicode
        case cancelled
    }

    /// Streams ASCII alphanumeric tokens directly over UTF-8 without allocating `[String]`
    /// or calling ICU `normalise`. Falls back immediately if any byte `>= 0x80` is seen.
    private static func streamASCIIFuzzyMatch(
        in text: String, queryASCII: [UInt8], allowed: Int,
        cancellation: ClipSearchCancellationToken?,
        dpPrev: inout [Int], dpCurr: inout [Int], tokenBytes: inout [UInt8]
    ) -> FuzzyScanOutcome {
        let queryCount = queryASCII.count

        func scan<S: Sequence>(
            _ utf8: S, dpPrev: inout [Int], dpCurr: inout [Int], tokenBytes: inout [UInt8]
        ) -> FuzzyScanOutcome where S.Element == UInt8 {
            var checkedTokens = 0
            tokenBytes.removeAll(keepingCapacity: true)
            for raw in utf8 {
                if raw >= 0x80 {
                    tokenBytes.removeAll(keepingCapacity: true)
                    return .needsUnicode
                }
                let lower = raw >= 65 && raw <= 90 ? raw + 32 : raw
                if (lower >= 97 && lower <= 122) || (lower >= 48 && lower <= 57) {
                    tokenBytes.append(lower)
                } else if !tokenBytes.isEmpty {
                    checkedTokens += 1
                    if checkedTokens.isMultiple(of: 256), cancellation?.isCancelled == true {
                        tokenBytes.removeAll(keepingCapacity: true)
                        return .cancelled
                    }
                    if abs(tokenBytes.count - queryCount) <= allowed,
                       ClipSearchIndex.editDistance(
                           tokenBytes, queryASCII, limit: allowed,
                           previous: &dpPrev, current: &dpCurr
                       ) <= allowed {
                        let matched = String(decoding: tokenBytes, as: UTF8.self)
                        tokenBytes.removeAll(keepingCapacity: true)
                        return .matched(matched)
                    }
                    tokenBytes.removeAll(keepingCapacity: true)
                }
            }
            if !tokenBytes.isEmpty {
                checkedTokens += 1
                if checkedTokens.isMultiple(of: 256), cancellation?.isCancelled == true {
                    tokenBytes.removeAll(keepingCapacity: true)
                    return .cancelled
                }
                if abs(tokenBytes.count - queryCount) <= allowed,
                   ClipSearchIndex.editDistance(
                       tokenBytes, queryASCII, limit: allowed,
                       previous: &dpPrev, current: &dpCurr
                   ) <= allowed {
                    let matched = String(decoding: tokenBytes, as: UTF8.self)
                    tokenBytes.removeAll(keepingCapacity: true)
                    return .matched(matched)
                }
                tokenBytes.removeAll(keepingCapacity: true)
            }
            return .noMatch
        }

        if let outcome = text.utf8.withContiguousStorageIfAvailable({ bytes in
            scan(bytes, dpPrev: &dpPrev, dpCurr: &dpCurr, tokenBytes: &tokenBytes)
        }) {
            return outcome
        }
        return scan(text.utf8, dpPrev: &dpPrev, dpCurr: &dpCurr, tokenBytes: &tokenBytes)
    }

    /// Streams Unicode lexical tokens directly over a normalised `String` without
    /// allocating a `[String]` array for all tokens in a 32KiB body.
    private static func streamUnicodeFuzzyMatch(
        in text: String, queryChars: [Character], allowed: Int,
        cancellation: ClipSearchCancellationToken?,
        dpPrev: inout [Int], dpCurr: inout [Int]
    ) -> FuzzyScanOutcome {
        let queryCount = queryChars.count
        var tokenChars: [Character] = []
        tokenChars.reserveCapacity(32)
        var checkedTokens = 0

        func evaluateToken(
            _ tokenChars: inout [Character], dpPrev: inout [Int], dpCurr: inout [Int]
        ) -> FuzzyScanOutcome? {
            guard !tokenChars.isEmpty else { return nil }
            checkedTokens += 1
            if checkedTokens.isMultiple(of: 256), cancellation?.isCancelled == true {
                return .cancelled
            }
            if abs(tokenChars.count - queryCount) <= allowed,
               ClipSearchIndex.editDistance(
                   tokenChars, queryChars, limit: allowed,
                   previous: &dpPrev, current: &dpCurr
               ) <= allowed {
                return .matched(String(tokenChars))
            }
            tokenChars.removeAll(keepingCapacity: true)
            return nil
        }

        for character in text {
            if character.isLetter || character.isNumber {
                tokenChars.append(character)
            } else if !tokenChars.isEmpty {
                if let outcome = evaluateToken(&tokenChars, dpPrev: &dpPrev, dpCurr: &dpCurr) {
                    return outcome
                }
            }
        }
        if !tokenChars.isEmpty,
           let outcome = evaluateToken(&tokenChars, dpPrev: &dpPrev, dpCurr: &dpCurr) {
            return outcome
        }
        return .noMatch
    }

    private static func lexicalTerms(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for character in text {
            if character.isLetter || character.isNumber { current.append(character) }
            else if !current.isEmpty { result.append(current); current = "" }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    // MARK: - Highlighting

    /// Every occurrence of any term, merged and in order, so a caller can walk the
    /// string once. Capped per term because highlighting the thousandth "the" in a
    /// pasted chapter helps nobody and costs a run of attributes each.
    static func ranges(in string: String, terms: [String], limit: Int = 80) -> [Range<String.Index>] {
        guard !terms.isEmpty, !string.isEmpty else { return [] }

        var found: [Range<String.Index>] = []
        for term in terms where !term.isEmpty {
            var cursor = string.startIndex
            var count = 0
            while count < limit, cursor < string.endIndex,
                  let hit = string.range(
                      of: term,
                      options: [.caseInsensitive, .diacriticInsensitive],
                      range: cursor..<string.endIndex
                  ) {
                found.append(hit)
                count += 1
                cursor = hit.upperBound > hit.lowerBound
                    ? hit.upperBound
                    : string.index(after: hit.lowerBound)
            }
        }
        guard !found.isEmpty else { return [] }

        found.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = [found[0]]
        for range in found.dropFirst() {
            let last = merged[merged.count - 1]
            if range.lowerBound <= last.upperBound {
                if range.upperBound > last.upperBound {
                    merged[merged.count - 1] = last.lowerBound..<range.upperBound
                }
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// A one-line window around the first hit, with ellipses where text was cut off.
    static func context(in text: String, terms: [String], radius: Int = 20) -> String? {
        var earliest: Range<String.Index>?
        for term in terms where !term.isEmpty {
            guard let hit = firstRange(of: term, in: text) else { continue }
            if earliest == nil || hit.lowerBound < earliest!.lowerBound { earliest = hit }
        }
        guard let hit = earliest else { return nil }
        return context(in: text, around: hit, radius: radius)
    }

    /// The same window, for a caller that already knows where the hit is — the search
    /// loop does, and finding it again is a second pass over the whole entry.
    static func context(
        in text: String, around hit: Range<String.Index>, radius: Int = 20
    ) -> String? {
        let start = text.index(hit.lowerBound, offsetBy: -radius, limitedBy: text.startIndex)
            ?? text.startIndex
        let end = text.index(hit.upperBound, offsetBy: radius, limitedBy: text.endIndex)
            ?? text.endIndex
        let slice = collapsingWhitespace(text[start..<end])
        guard !slice.isEmpty else { return nil }

        return (start > text.startIndex ? "…" : "") + slice + (end < text.endIndex ? "…" : "")
    }

    /// Runs of whitespace squeezed to one space, and the ends trimmed.
    ///
    /// Hand-written rather than `replacingOccurrences(of: "\\s+", options:
    /// .regularExpression)`: that call compiles the pattern afresh every time, and this
    /// runs once per matching row of a search — a hundred regular expressions built and
    /// thrown away per keystroke, for a substitution a single walk does.
    private static func collapsingWhitespace(_ slice: Substring) -> String {
        var out = ""
        out.reserveCapacity(slice.count)
        var pendingSpace = false
        for character in slice {
            guard !character.isWhitespace else {
                // Held rather than written, so a run at the very end leaves nothing
                // behind — which is what the trim used to do.
                pendingSpace = !out.isEmpty
                continue
            }
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
            out.append(character)
        }
        return out
    }
}
