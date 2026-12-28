import AppKit
import CryptoKit
import ImageIO
import XCTest

@testable import Hyper

final class StorageUIOptimizationTests: XCTestCase {
    private var roots: [URL] = []
    private var managers: [ClipboardManager] = []

    override func tearDown() {
        managers.removeAll()
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots.removeAll()
        AppIconCache.shared.purge()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeTempRoot(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hyper-storage-ui-\(label)-\(UUID().uuidString)", isDirectory: true
        )
        roots.append(url)
        return url
    }

    private func makeStore(at root: URL) -> ClipStore {
        let store = ClipStore(root: root)
        let loaded = expectation(description: "store loaded")
        let filters = expectation(description: "smart filters loaded")
        store.whenLoaded { loaded.fulfill() }
        store.whenSmartFiltersLoaded { filters.fulfill() }
        wait(for: [loaded, filters], timeout: 5)
        return store
    }

    private func makePNG(width: Int = 64, height: Int = 64) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(NSColor.systemTeal.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, "public.png" as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func makeRecord(
        _ preview: String,
        kind: ClipKind = .text,
        id: UUID = UUID(),
        createdAt: Date = Date(timeIntervalSince1970: 2_000_000_000),
        hasThumbnail: Bool = false
    ) -> ClipRecord {
        ClipRecord(
            id: id,
            createdAt: createdAt,
            kind: kind,
            preview: preview,
            digest: "digest-\(id.uuidString)",
            byteSize: max(1, preview.utf8.count),
            sourceBundleID: "com.example.test",
            sourceName: "TestApp",
            hasThumbnail: hasThumbnail,
            pixelWidth: kind == .image ? 640 : nil,
            pixelHeight: kind == .image ? 480 : nil
        )
    }

    private func uuid(forSlot slot: Int, tag: UInt8) -> UUID {
        let firstByte = UInt8(slot & 0xFF)
        return UUID(uuid: (
            firstByte, tag, 0x10, 0x20,
            0x30, 0x40, 0x45, 0x60,
            0x80, 0x90, 0xA0, 0xB0,
            0xC0, 0xD0, 0xE0, 0xF0
        ))
    }

    private func appendLE(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private func appendLE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private func appendLE(_ value: UInt64, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private func makeSignedBinarySegment(
        version: UInt32 = UInt32(ClipSearchIndex.formatVersion),
        slot: UInt32,
        docCount: UInt32,
        payload: Data,
        flags: UInt32 = 0
    ) -> Data {
        var out = Data([0x48, 0x59, 0x53, 0x49]) // "HYSI"
        appendLE(version, to: &out)
        appendLE(slot, to: &out)
        appendLE(docCount, to: &out)
        appendLE(UInt32(payload.count), to: &out)
        appendLE(flags, to: &out)
        out.append(payload)
        let checksum = SHA256.hash(data: out)
        checksum.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                out.append(base.assumingMemoryBound(to: UInt8.self), count: 8)
            }
        }
        return out
    }

    private func makeEncodedDocPayload(
        id: UUID,
        bodyRaw: UInt64,
        recordDigest: String = "rec-digest",
        entryDigest: String = String(repeating: "a", count: 64)
    ) -> Data {
        var payload = Data()
        var rawUUID = id.uuid
        withUnsafeBytes(of: &rawUUID) { payload.append(contentsOf: $0) }
        appendLE(UInt16(recordDigest.utf8.count), to: &payload)
        payload.append(Data(recordDigest.utf8))
        appendLE(UInt16(entryDigest.utf8.count), to: &payload)
        payload.append(Data(entryDigest.utf8))
        appendLE(UInt16(0), to: &payload) // textDigestLen
        appendLE(UInt32(0), to: &payload) // pinyinLen
        appendLE(UInt32(0), to: &payload) // initialsLen
        payload.append(1) // overflowed
        appendLE(bodyRaw, to: &payload)
        appendLE(UInt32(ClipSearchIndex.gramFilterByteCount), to: &payload)
        payload.append(Data(count: ClipSearchIndex.gramFilterByteCount))
        return payload
    }

    private func spin(until predicate: () -> Bool, timeout: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    // MARK: - 1. Binary Segment Decoder & replaceSegment Hardening

    func testDecodeSegmentRejectsCraftedBodyOverflowDocCountDoSAndWrongSlotUUID() {
        let slot = 3
        let validID = uuid(forSlot: slot, tag: 1)

        // 1) Crafted header claiming docCount = 20_000 with tiny payload must fail
        //    immediately before allocating 20_000 * 12 KiB (~246 MB).
        let dosSegment = makeSignedBinarySegment(
            slot: UInt32(slot), docCount: 20_000, payload: Data(repeating: 0xAA, count: 64)
        )
        XCTAssertThrowsError(try ClipSearchIndex.decodeSegment(dosSegment, expectedSlot: slot)) {
            XCTAssertEqual($0 as? ClipSearchIndex.Failure, .malformed)
        }

        // 2) Crafted bodyRaw > maximumResidentBytes (including Int.max) must throw
        //    cleanly instead of trapping on `+` inside `estimate(document:)`.
        for craftedBodyRaw in [
            UInt64(ClipSearchIndex.maximumResidentBytes) + 1,
            UInt64(Int.max),
        ] {
            let payload = makeEncodedDocPayload(id: validID, bodyRaw: craftedBodyRaw)
            let bytes = makeSignedBinarySegment(slot: UInt32(slot), docCount: 1, payload: payload)
            XCTAssertThrowsError(try ClipSearchIndex.decodeSegment(bytes, expectedSlot: slot)) {
                XCTAssertEqual($0 as? ClipSearchIndex.Failure, .budgetExceeded)
            }
        }

        // 3) Crafted document whose UUID belongs to a different slot must be rejected.
        let wrongSlotID = uuid(forSlot: (slot + 1) % ClipSearchIndex.segmentCount, tag: 2)
        let wrongSlotPayload = makeEncodedDocPayload(id: wrongSlotID, bodyRaw: 512)
        let wrongSlotBytes = makeSignedBinarySegment(
            slot: UInt32(slot), docCount: 1, payload: wrongSlotPayload
        )
        XCTAssertThrowsError(
            try ClipSearchIndex.decodeSegment(wrongSlotBytes, expectedSlot: slot)
        ) {
            XCTAssertEqual($0 as? ClipSearchIndex.Failure, .malformed)
        }
    }

    func testReplaceSegmentRejectsDuplicatePackedIDsWrongSlotOverflowAndOverheadBudget() {
        let slot = 2
        let idA = uuid(forSlot: slot, tag: 10)
        let idB = uuid(forSlot: slot, tag: 11)
        let idWrongSlot = uuid(forSlot: (slot + 1) % ClipSearchIndex.segmentCount, tag: 12)
        let digest = String(repeating: "b", count: 64)

        func makeDoc(body: Int = 512, withFilter: Bool = false) -> ClipSearchIndex.Document {
            ClipSearchIndex.Document(
                recordDigest: "rec",
                entryDigest: digest,
                overflowed: true,
                bodyResidentBytes: body,
                gramFilter: withFilter ? Data(count: ClipSearchIndex.gramFilterByteCount) : Data()
            )
        }

        var index = ClipSearchIndex.empty

        // packedFilterIDs empty while packedFilters non-empty -> malformed.
        let orphanFilters = ClipSearchIndex.Segment(
            slot: slot,
            documents: [idA: makeDoc()],
            packedFilterIDs: [],
            packedFilters: Data(count: ClipSearchIndex.gramFilterByteCount)
        )
        XCTAssertThrowsError(try index.replaceSegment(orphanFilters)) {
            XCTAssertEqual($0 as? ClipSearchIndex.Failure, .malformed)
        }

        // Duplicate UUID in packedFilterIDs -> malformed.
        let duplicatePacked = ClipSearchIndex.Segment(
            slot: slot,
            documents: [idA: makeDoc(), idB: makeDoc()],
            packedFilterIDs: [idA, idA],
            packedFilters: Data(count: 2 * ClipSearchIndex.gramFilterByteCount)
        )
        XCTAssertThrowsError(try index.replaceSegment(duplicatePacked)) {
            XCTAssertEqual($0 as? ClipSearchIndex.Failure, .malformed)
        }

        // Document UUID belonging to a different slot -> malformed.
        let wrongSlot = ClipSearchIndex.Segment(
            slot: slot,
            documents: [idWrongSlot: makeDoc(withFilter: true)]
        )
        XCTAssertThrowsError(try index.replaceSegment(wrongSlot)) {
            XCTAssertEqual($0 as? ClipSearchIndex.Failure, .malformed)
        }

        // Crafted Document with Int.max or negative bodyResidentBytes must never trap.
        let overflowBody = ClipSearchIndex.Segment(
            slot: slot,
            documents: [idA: makeDoc(body: Int.max, withFilter: true)]
        )
        XCTAssertThrowsError(try index.replaceSegment(overflowBody)) {
            XCTAssertEqual($0 as? ClipSearchIndex.Failure, .budgetExceeded)
        }

        let negativeBody = ClipSearchIndex.Segment(
            slot: slot,
            documents: [idA: makeDoc(body: -1, withFilter: true)]
        )
        XCTAssertThrowsError(try index.replaceSegment(negativeBody)) {
            XCTAssertEqual($0 as? ClipSearchIndex.Failure, .malformed)
        }

        // Budget check must account for perDocumentOverheadBytes before mutating self.
        let docBody = 100
        let docEstimate = docBody + 512 + 64 + ClipSearchIndex.gramFilterByteCount
        let reserve = 64 * 1024
        let tightBudget = reserve + docEstimate + ClipSearchIndex.perDocumentOverheadBytes - 1
        var tightIndex = ClipSearchIndex.build(
            records: [], entries: [:], maximumResidentBytes: tightBudget
        )
        let oneDocSegment = ClipSearchIndex.Segment(
            slot: slot,
            documents: [idA: makeDoc(body: docBody)],
            packedFilterIDs: [idA],
            packedFilters: Data(count: ClipSearchIndex.gramFilterByteCount)
        )
        XCTAssertThrowsError(try tightIndex.replaceSegment(oneDocSegment)) {
            XCTAssertEqual($0 as? ClipSearchIndex.Failure, .budgetExceeded)
        }
        XCTAssertTrue(tightIndex.documentIDs.isEmpty)
        XCTAssertEqual(tightIndex.estimatedResidentBytes, 0)
    }

    // MARK: - 2. NFD Combining Marks & CJK/Emoji Gram Fast-Skip

    func testSearchMatchesNFDDecomposedTextAsExactWithoutSplittingCombiningMark() throws {
        let nfd = "cafe\u{0301}"
        XCTAssertEqual(nfd.utf8.count, 6, "literal must remain NFD-decomposed")

        let range = try XCTUnwrap(ClipSearch.firstRange(of: "cafe", in: nfd))
        XCTAssertEqual(range, nfd.startIndex..<nfd.endIndex)

        let row = makeRecord(nfd)
        let entry = try XCTUnwrap(ClipSearch.makeEntry(text: nfd))
        let index = ClipSearchIndex.build(records: [row], entries: [row.id: entry])
        let snapshot = ClipSearchSnapshot(
            records: [row], index: [row.id: entry], invertedIndex: index
        )

        let outcome = ClipSearch.run(
            ClipSearchRequest(query: try ClipQueryParser.parse("cafe")), in: snapshot
        )
        XCTAssertEqual(outcome.records.map(\.id), [row.id])
        let explanation = try XCTUnwrap(outcome.matchExplanations[row.id]?.first)
        XCTAssertEqual(explanation.kind, .exact)
        XCTAssertEqual(explanation.matchedText, nfd)
        XCTAssertEqual(
            explanation.utf16Range, NSRange(location: 0, length: (nfd as NSString).length)
        )

        // CRLF boundary must also match Foundation's grapheme-aware range(of:).
        let crlf = "line\r\nnext"
        XCTAssertEqual(
            ClipSearch.firstRange(of: "line\r", in: crlf),
            crlf.range(of: "line\r", options: [.caseInsensitive, .diacriticInsensitive])
        )
    }

    func testGramFastSkipPreservesRecallForCJKEmojiHangulAndAccentedLatin() throws {
        let samples = [
            "剪贴板 SwiftTool 🎉 2027",
            "Éclair Über résumé",
            "한글 KeyboardMatrix",
        ]
        let rows = samples.map { makeRecord($0) }
        let entries = Dictionary(uniqueKeysWithValues: zip(rows, samples).map {
            ($0.0.id, ClipSearch.makeEntry(text: $0.1)!)
        })
        let index = ClipSearchIndex.build(records: rows, entries: entries)
        let snapshot = ClipSearchSnapshot(records: rows, index: entries, invertedIndex: index)

        for (query, expectedIndex) in [
            ("swifttool", 0),
            ("eclair", 1),
            ("resume", 1),
            ("keyboardmatrix", 2),
        ] {
            let outcome = ClipSearch.run(
                ClipSearchRequest(query: try ClipQueryParser.parse(query)), in: snapshot
            )
            XCTAssertEqual(outcome.records.map(\.id), [rows[expectedIndex].id], "query=\(query)")
        }
    }

    // MARK: - 3. ClipStore Launch Skips Image Payloads & Reuses v6 Pinyin/Initials

    func testClipStoreRelaunchSkipsImagePayloadReadsAndReusesV6CachedPinyinAndInitials() throws {
        let root = makeTempRoot("v6-relaunch")
        var store1: ClipStore? = makeStore(at: root)

        let png = try makePNG()
        let imagePayload: ClipPayload = [[
            NSPasteboard.PasteboardType.png.rawValue: png,
            "public.utf8-plain-text": Data("image_payload_never_backfill_marker".utf8),
        ]]
        let imageRecord = try XCTUnwrap(store1).insert(ClipStore.Insertion(
            payload: imagePayload,
            kind: .image,
            oversized: false,
            byteSize: png.count,
            sourceBundleID: "com.example.preview",
            sourceName: "Preview"
        ))

        let chineseText = "剪贴板搜索缓存复用测试"
        let textPayload: ClipPayload = [["public.utf8-plain-text": Data(chineseText.utf8)]]
        let textRecord = try XCTUnwrap(store1).insert(ClipStore.Insertion(
            payload: textPayload,
            kind: .text,
            oversized: false,
            byteSize: chineseText.utf8.count,
            sourceBundleID: "com.example.notes",
            sourceName: "Notes"
        ))

        XCTAssertTrue(try XCTUnwrap(store1).flushNow())
        try XCTUnwrap(store1).waitForPendingWrites()
        store1 = nil

        let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let imageSearchSidecar = resolvedRoot
            .appendingPathComponent("search/\(imageRecord.id.uuidString).txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: imageSearchSidecar.path))

        // Open the persisted v6 segment and inject sentinel cached pinyin/initials under
        // the exact textDigest so relaunch proves reuse without calling CFStringTransform.
        let textSlot = ClipSearchIndex.slot(for: textRecord.id)
        let segmentRelative = String(format: "search-index/segment-%02d.json", textSlot)
        let segmentURL = resolvedRoot.appendingPathComponent(segmentRelative)
        let vault = ClipboardVault(
            provider: EphemeralClipboardVaultKeyProvider(scope: resolvedRoot.path)
        )
        XCTAssertEqual(vault.prepare(library: .encryptedV2), .ready)
        let context = ClipboardVault.storageContext(relativePath: segmentRelative)
        let sealedSegment = try Data(contentsOf: segmentURL)
        let plainSegment = try vault.open(sealedSegment, context: context)
        var decoded = try ClipSearchIndex.decodeSegment(plainSegment, expectedSlot: textSlot)
        var doc = try XCTUnwrap(decoded.documents[textRecord.id])
        XCTAssertEqual(doc.textDigest, ClipSearchIndex.textDigest(chineseText))
        XCTAssertFalse(doc.pinyin.isEmpty)
        XCTAssertFalse(doc.initials.isEmpty)

        let sentinelPinyin = "cachedpinyinsentinel"
        let sentinelInitials = "cps"
        let sentinelEntry = ClipSearchEntry(
            text: chineseText, pinyin: sentinelPinyin, initials: sentinelInitials
        )
        doc.pinyin = sentinelPinyin
        doc.initials = sentinelInitials
        doc.entryDigest = ClipSearchIndex.digest(sentinelEntry)
        decoded.documents[textRecord.id] = doc
        let modifiedBytes = try ClipSearchIndex.encodedSegment(decoded)
        let resealed = try vault.seal(modifiedBytes, context: context)
        try resealed.write(to: segmentURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: segmentURL.path
        )

        // Relaunch a fresh ClipStore at the same root.
        let store2 = ClipStore(root: root)
        let loaded = expectation(description: "relaunch store loaded")
        let searchReady = expectation(description: "relaunch search index loaded")
        store2.onSearchIndexLoaded = { searchReady.fulfill() }
        store2.whenLoaded { loaded.fulfill() }
        wait(for: [loaded, searchReady], timeout: 5)

        let snapshot = store2.searchSnapshot()
        XCTAssertNil(
            snapshot.index[imageRecord.id],
            "image records must not be decrypted or indexed during loadSearchIndex"
        )
        XCTAssertTrue(
            store2.search("image_payload_never_backfill_marker", kind: nil, pinnedOnly: false)
                .isEmpty
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: imageSearchSidecar.path))

        let reused = try XCTUnwrap(snapshot.index[textRecord.id])
        XCTAssertEqual(reused.pinyin, sentinelPinyin)
        XCTAssertEqual(reused.initials, sentinelInitials)
    }

    // MARK: - 4. Prefetch-Before-onAppear & Memory Pressure Warning Reload

    func testPrefetchResolvingBeforeVisualDidAppearCommitsImmediatelyForReadyAndUnavailable() throws {
        for shouldSucceed in [true, false] {
            let root = makeTempRoot("prefetch-\(shouldSucceed)")
            let store = makeStore(at: root)
            let png = try makePNG()
            let record = store.insert(ClipStore.Insertion(
                payload: [[NSPasteboard.PasteboardType.png.rawValue: png]],
                kind: .image,
                oversized: false,
                byteSize: png.count,
                sourceBundleID: "com.example.shot",
                sourceName: "Shot"
            ))
            store.waitForPendingWrites()

            let queue = PasteQueue(storeURL: root.appendingPathComponent("queue.json"))
            queue.restore()
            let manager = ClipboardManager(store: store, queue: queue)
            managers.append(manager)

            let cache = ClipPreviewCache(
                configuration: .init(maxCost: 1024 * 1024, maxCount: 16, workerCount: 2),
                loader: { _ in
                    if shouldSucceed {
                        let image = NSImage(size: NSSize(width: 16, height: 16))
                        return .success(
                            ClipPreviewAsset(image: image, files: [], overflowFileCount: 0),
                            cost: 100
                        )
                    } else {
                        return .failure(.missing)
                    }
                }
            )
            let model = ClipboardPanelModel(manager: manager, previewCache: cache)
            // `panelWillShow` triggers `updateVisualPrefetch(around: 0)` before `.onAppear`.
            model.panelWillShow()

            spin(until: {
                switch model.visualState(for: record) {
                case .ready where shouldSucceed: return true
                case .unavailable(.missing) where !shouldSucceed: return true
                default: return false
                }
            })

            let revisionBeforeAppear = model.visualRevision
            model.visualDidAppear(record)
            spin(until: { model.visualRevision > revisionBeforeAppear })

            XCTAssertGreaterThan(
                model.visualRevision, revisionBeforeAppear,
                "visualDidAppear must schedule a commit when prefetch already resolved (success=\(shouldSucceed))"
            )
            if shouldSucceed {
                guard case .ready = model.visualState(for: record) else {
                    return XCTFail("expected .ready state")
                }
            } else {
                guard case .unavailable(.missing) = model.visualState(for: record) else {
                    return XCTFail("expected .unavailable(.missing) state")
                }
            }
        }
    }

    func testMemoryPressureWarningWhileVisibleResumesEvictedVisibleRowsAndPreviewCard() throws {
        let root = makeTempRoot("pressure-warning")
        let store = makeStore(at: root)
        var records: [ClipRecord] = []
        for idx in 0..<4 {
            let png = try makePNG(width: 32 + idx, height: 32)
            records.append(store.insert(ClipStore.Insertion(
                payload: [[NSPasteboard.PasteboardType.png.rawValue: png]],
                kind: .image,
                oversized: false,
                byteSize: png.count,
                sourceBundleID: "com.example.shot",
                sourceName: "Shot"
            )))
        }
        store.waitForPendingWrites()

        let queue = PasteQueue(storeURL: root.appendingPathComponent("queue.json"))
        queue.restore()
        let manager = ClipboardManager(store: store, queue: queue)
        managers.append(manager)

        let lock = NSLock()
        var totalLoads = 0
        // Capacity holds 6 entries (cost 600) so all 4 visible rows + 1 pane preview fit.
        // On `.warning`, trim keeps 25% (maxCost 150, maxCount 1), evicting 4 of the 5.
        let cache = ClipPreviewCache(
            configuration: .init(maxCost: 600, maxCount: 6, workerCount: 2),
            loader: { _ in
                lock.lock()
                totalLoads += 1
                lock.unlock()
                let image = NSImage(size: NSSize(width: 16, height: 16))
                return .success(
                    ClipPreviewAsset(image: image, files: [], overflowFileCount: 0),
                    cost: 100
                )
            }
        )
        let model = ClipboardPanelModel(manager: manager, previewCache: cache)
        model.panelWillShow()
        for record in model.results {
            model.visualDidAppear(record)
        }
        model.pinPreview()
        let previewed = try XCTUnwrap(model.previewRecord)
        model.paneVisualDidAppear(previewed, highDetail: false)

        spin(until: {
            let rowsReady = model.results.allSatisfy {
                if case .ready = model.visualState(for: $0) { return true }
                return false
            }
            let paneReady: Bool
            if case .ready = model.paneVisualState(for: previewed) { paneReady = true }
            else { paneReady = false }
            return rowsReady && paneReady
        })
        lock.lock()
        let loadsBeforeWarning = totalLoads
        lock.unlock()
        XCTAssertEqual(loadsBeforeWarning, 5)

        cache.simulateMemoryPressure(critical: false)

        spin(until: {
            lock.lock()
            let reloaded = totalLoads >= loadsBeforeWarning + 4
            lock.unlock()
            guard reloaded else { return false }
            let rowsReady = model.results.allSatisfy {
                if case .ready = model.visualState(for: $0) { return true }
                return false
            }
            let paneReady: Bool
            if case .ready = model.paneVisualState(for: previewed) { paneReady = true }
            else { paneReady = false }
            return rowsReady && paneReady
        }, timeout: 3)

        lock.lock()
        let loadsAfterWarning = totalLoads
        lock.unlock()
        XCTAssertEqual(
            loadsAfterWarning, loadsBeforeWarning + 4,
            "the 4 evicted entries must reload while the 1 retained entry avoids redundant reload"
        )
        for record in model.results {
            guard case .ready = model.visualState(for: record) else {
                return XCTFail("visible row remained blank after .warning memory pressure")
            }
        }
        guard case .ready = model.paneVisualState(for: previewed) else {
            return XCTFail("preview card remained blank after .warning memory pressure")
        }

        // Critical pressure purges every entry (including the preview card) and must
        // seamlessly reload both all visible rows and the preview card while visible.
        cache.simulateMemoryPressure(critical: true)
        spin(until: {
            lock.lock()
            let reloaded = totalLoads >= loadsAfterWarning + 5
            lock.unlock()
            guard reloaded else { return false }
            let rowsReady = model.results.allSatisfy {
                if case .ready = model.visualState(for: $0) { return true }
                return false
            }
            let paneReady: Bool
            if case .ready = model.paneVisualState(for: previewed) { paneReady = true }
            else { paneReady = false }
            return rowsReady && paneReady
        }, timeout: 3)

        lock.lock()
        let loadsAfterCritical = totalLoads
        lock.unlock()
        XCTAssertEqual(loadsAfterCritical, loadsAfterWarning + 5)
    }

    // MARK: - 5. panelDidHide vs panelDidUnload & Presentation createdAt Cache

    func testPanelDidUnloadClearsListSheetsAndVisibleVisualsWhilePanelDidHidePreservesSheets() throws {
        let root = makeTempRoot("unload-vs-hide")
        let store = makeStore(at: root)
        for idx in 0..<4 {
            let png = try makePNG(width: 24 + idx, height: 24)
            store.insert(ClipStore.Insertion(
                payload: [[NSPasteboard.PasteboardType.png.rawValue: png]],
                kind: .image,
                oversized: false,
                byteSize: png.count,
                sourceBundleID: "com.example.shot",
                sourceName: "Shot"
            ))
        }
        store.waitForPendingWrites()

        let queue = PasteQueue(storeURL: root.appendingPathComponent("queue.json"))
        queue.restore()
        let manager = ClipboardManager(store: store, queue: queue)
        managers.append(manager)

        let cache = ClipPreviewCache(loader: { _ in .failure(.unavailable) })
        let model = ClipboardPanelModel(manager: manager, previewCache: cache)
        model.panelWillShow()

        XCTAssertEqual(model.results.count, 4)
        XCTAssertEqual(model.blocks, [.grid(0..<4)])
        model.registerSheet(ClipSheetRegistration(
            range: 0..<4,
            frame: CGRect(x: 0, y: 0, width: 380, height: 200),
            metrics: ImageGridMetrics(width: 380, count: 4)
        ))
        model.visualDidAppear(model.results[0])

        XCTAssertEqual(model.sheetRegistrations.count, 1)
        XCTAssertEqual(model.visibleVisualIDs, [model.results[0].id])

        model.panelDidHide()
        XCTAssertEqual(
            model.sheetRegistrations.count, 1,
            "panelDidHide must preserve sheetRegistrations while the view tree stays mounted"
        )
        XCTAssertFalse(model.visibleVisualIDs.isEmpty)
        XCTAssertFalse(model.list.records.isEmpty)

        model.panelDidUnload()
        XCTAssertEqual(model.list, .empty)
        XCTAssertTrue(model.sheetRegistrations.isEmpty)
        XCTAssertTrue(model.visibleVisualIDs.isEmpty)
    }

    func testPresentationCacheUpdatesSpokenTimeWhenCreatedAtChanges() {
        let root = makeTempRoot("presentation-time")
        let store = makeStore(at: root)
        let queue = PasteQueue(storeURL: root.appendingPathComponent("queue.json"))
        queue.restore()
        let manager = ClipboardManager(store: store, queue: queue)
        managers.append(manager)

        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let model = ClipboardPanelModel(manager: manager)
        model.clockSource = { now }
        model.panelWillShow()
        model.setVoiceOverEnabled(true)

        let id = UUID()
        var record = makeRecord("re-copied text", id: id, createdAt: now.addingTimeInterval(-7200))
        let oldSpoken = model.presentation(for: record).spokenTime
        record.createdAt = now
        let newSpoken = model.presentation(for: record).spokenTime

        XCTAssertNotNil(oldSpoken)
        XCTAssertNotNil(newSpoken)
        XCTAssertNotEqual(oldSpoken, newSpoken)
    }

    // MARK: - 6. ClipDragItem Weak Primary Provider

    func testClipDragItemReleasesPrimaryProviderWeakly() {
        weak var weakPrimary: NSItemProvider?
        autoreleasepool {
            let first = NSItemProvider()
            let second = NSItemProvider()
            let primary = ClipDragItem.primaryProvider(bundling: [first, second])
            weakPrimary = primary
            XCTAssertEqual(ClipDragItem.providers(representedBy: primary).count, 2)
        }
        XCTAssertNil(weakPrimary, "ClipDragItem must not retain primary NSItemProvider")

        weak var weakFilePrimary: NSItemProvider?
        autoreleasepool {
            let urls = [
                URL(fileURLWithPath: "/tmp/clip-drag-a.txt"),
                URL(fileURLWithPath: "/tmp/clip-drag-b.txt"),
            ]
            let providers = ClipDragItem.fileProviders(for: urls)
            let primary = ClipDragItem.primaryProvider(bundling: providers)
            weakFilePrimary = primary
            XCTAssertEqual(ClipDragItem.providers(representedBy: primary).count, 2)
        }
        XCTAssertNil(weakFilePrimary, "file provider bundle must not create a retain cycle")
    }

    // MARK: - 7. ClipEditorModel.canSave

    func testClipEditorModelCanSaveShortCircuitsWhitespaceAndNonWhitespace() {
        let model = ClipEditorModel()
        model.text = ""
        XCTAssertFalse(model.canSave)

        model.text = "   \t\n\r\n   "
        XCTAssertFalse(model.canSave)

        model.text = String(repeating: " \t\n", count: 5_000)
        XCTAssertFalse(model.canSave)

        model.text = " \n x \t "
        XCTAssertTrue(model.canSave)

        model.text = "a" + String(repeating: " ", count: 50_000)
        XCTAssertTrue(model.canSave)
    }

    // MARK: - 8. AppIconCache Miss Recovery with Explicit resolvedURL

    func testAppIconCacheRecoversFromMissesWhenResolvedURLIsSupplied() {
        AppIconCache.shared.purge()
        let bogusBundleID = "com.indincys.hyper.nonexistent.\(UUID().uuidString)"

        XCTAssertNil(AppIconCache.shared.appIcon(bundleID: bogusBundleID))
        XCTAssertNil(AppIconCache.shared.appIcon(bundleID: bogusBundleID, resolvedURL: nil))

        let existingAppURL = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        let recovered = AppIconCache.shared.appIcon(
            bundleID: bogusBundleID, resolvedURL: existingAppURL
        )
        XCTAssertNotNil(recovered)

        // Subsequent lookup without resolvedURL must now hit the cache instead of `misses`.
        let cached = AppIconCache.shared.appIcon(bundleID: bogusBundleID)
        XCTAssertTrue(cached === recovered)
    }

    // MARK: - 9. ClipZoomableImageView Drag Cleanup

    func testClipZoomableImageViewClearsDraggingOnRecordChangeAndDismantle() {
        let view = ClipZoomableImageView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.image = NSImage(size: NSSize(width: 800, height: 600))
        view.recordID = UUID()

        let downEvent = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: CGPoint(x: 100, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 0
        )!

        view.applyZoom(factor: 2, at: CGPoint(x: 100, y: 100))
        view.mouseDown(with: downEvent)
        XCTAssertTrue(view.isDragging)

        view.recordID = UUID()
        XCTAssertFalse(view.isDragging)
        XCTAssertFalse(view.isZoomed)

        view.applyZoom(factor: 2, at: CGPoint(x: 100, y: 100))
        view.mouseDown(with: downEvent)
        XCTAssertTrue(view.isDragging)

        ClipZoomableImage.dismantleNSView(view, coordinator: ())
        XCTAssertFalse(view.isDragging)
        XCTAssertNil(view.image)
    }
}
