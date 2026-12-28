import AppKit
import CoreGraphics
import Foundation
import UniformTypeIdentifiers
import XCTest

@testable import Hyper

final class CorePipelineOptimizationTests: XCTestCase {
    private var tempRoot: URL!
    private var pasteboard: NSPasteboard!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hyper-core-pipeline-opt-tests-\(UUID().uuidString)", isDirectory: true
        )
        pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
    }

    override func tearDownWithError() throws {
        pasteboard?.clearContents()
        pasteboard = nil
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
    }

    // MARK: - ClipboardManager restore lifetime

    func testClipboardManagerPasteRestoreDoesNotLeakAfterFiringOrCancelling() throws {
        let store = ClipStore(root: tempRoot)
        let loaded = expectation(description: "store loaded")
        store.whenLoaded { loaded.fulfill() }
        wait(for: [loaded], timeout: 5)
        defer { store.waitForPendingWrites() }

        let queue = PasteQueue(storeURL: tempRoot.appendingPathComponent("queue.json"))
        queue.restore()

        let payload: ClipPayload = [[UTType.utf8PlainText.identifier: Data("pasted".utf8)]]
        let record = store.insert(
            ClipStore.Insertion(
                payload: payload,
                kind: .text,
                oversized: false,
                byteSize: ClipPayloadCoder.byteSize(payload),
                sourceBundleID: nil,
                sourceName: "Tests"
            )
        )
        store.waitForPendingWrites()

        func makeEnvironment(
            onSchedule: @escaping (DispatchWorkItem) -> Void
        ) -> ClipboardManager.PasteEnvironment {
            ClipboardManager.PasteEnvironment(
                pasteboard: pasteboard,
                accessibilityStatus: { .granted },
                activate: { _, completion in completion(.ready) },
                sendPaste: { .success(Paster.EventDelivery(eventCount: 2)) },
                scheduleRestore: { _, work in onSchedule(work) },
                afterHyperRelease: { body in body() }
            )
        }

        var settings = ClipboardSettings()
        settings.restoreAfterPaste = true

        // 1. After the scheduled restore fires, neither the work item nor the manager leaks.
        pasteboard.clearContents()
        pasteboard.setString("original-fire", forType: .string)
        var firedWork: DispatchWorkItem?
        weak var weakFiredManager: ClipboardManager?
        try autoreleasepool {
            let manager = ClipboardManager(
                store: store,
                queue: queue,
                settings: settings,
                pasteEnvironment: makeEnvironment { firedWork = $0 }
            )
            weakFiredManager = manager
            _ = manager.paste(
                records: [record], merged: false, plainTextOnly: false, activating: nil
            )
            let work = try XCTUnwrap(firedWork)
            XCTAssertEqual(pasteboard.string(forType: .string), "pasted")
            work.perform()
            XCTAssertEqual(pasteboard.string(forType: .string), "original-fire")
        }
        XCTAssertNotNil(firedWork)
        XCTAssertNil(
            weakFiredManager,
            "ClipboardManager must deallocate after scheduled restore fires even while the work item is still referenced"
        )
        firedWork = nil

        // 2. After stop() cancels a pending restore, the work item is cancelled and the manager deallocates.
        pasteboard.clearContents()
        pasteboard.setString("original-cancel", forType: .string)
        var cancelledWork: DispatchWorkItem?
        weak var weakCancelledManager: ClipboardManager?
        autoreleasepool {
            let manager = ClipboardManager(
                store: store,
                queue: queue,
                settings: settings,
                pasteEnvironment: makeEnvironment { cancelledWork = $0 }
            )
            weakCancelledManager = manager
            _ = manager.paste(
                records: [record], merged: false, plainTextOnly: false, activating: nil
            )
            manager.stop()
        }
        let retainedCancelledWork = try XCTUnwrap(cancelledWork)
        XCTAssertTrue(retainedCancelledWork.isCancelled)
        XCTAssertNil(
            weakCancelledManager,
            "ClipboardManager must deallocate after restore is cancelled even while the work item is still referenced"
        )
        retainedCancelledWork.perform()
        XCTAssertEqual(pasteboard.string(forType: .string), "pasted")
    }

    // MARK: - ClipboardMonitor suspend / stop / waitForChange

    func testClipboardMonitorStopWhileSuspendedClearsSuspendedForSubsequentSuspend() {
        let monitor = ClipboardMonitor(pasteboard: pasteboard, activeApplication: { nil })
        defer { monitor.stop() }

        monitor.start()
        XCTAssertTrue(monitor.isRunning)

        monitor.suspend()
        XCTAssertFalse(monitor.isRunning)

        monitor.stop()
        XCTAssertFalse(monitor.isRunning)

        monitor.start()
        XCTAssertTrue(monitor.isRunning)

        monitor.suspend()
        XCTAssertFalse(
            monitor.isRunning,
            "stop() while suspended must clear suspended so a later start()+suspend() actually stops polling"
        )

        monitor.resume()
        XCTAssertTrue(monitor.isRunning)
    }

    func testClipboardMonitorWaitForChangeInvokesCompletionWithFalseWhenStopped() {
        let monitor = ClipboardMonitor(pasteboard: pasteboard, activeApplication: { nil })
        defer { monitor.stop() }

        var results: [Bool] = []
        monitor.waitForChange(timeout: 5) { changed in
            results.append(changed)
        }

        monitor.stop()
        XCTAssertEqual(results, [false])

        // Repeated stop() must not invoke the completion a second time.
        monitor.stop()
        XCTAssertEqual(results, [false])

        // An overlapping waitForChange also resolves the superseded caller with false.
        var supersededResults: [Bool] = []
        var latestResults: [Bool] = []
        monitor.waitForChange(timeout: 5) { supersededResults.append($0) }
        monitor.waitForChange(timeout: 5) { latestResults.append($0) }
        XCTAssertEqual(supersededResults, [false])
        XCTAssertEqual(latestResults, [])

        monitor.stop()
        XCTAssertEqual(supersededResults, [false])
        XCTAssertEqual(latestResults, [false])
    }

    // MARK: - Paster snapshot & restore policy

    func testPasterRestoreSanitizesManuallyConstructedSnapshots() {
        pasteboard.setString("before", forType: .string)
        let disallowedType = "com.example.untrusted.private-blob"
        let mixedSnapshot = Paster.PasteboardSnapshot(
            payload: [[
                disallowedType: Data([0xde, 0xad, 0xbe, 0xef]),
                UTType.utf8PlainText.identifier: Data("safe-text".utf8),
            ]],
            changeCount: pasteboard.changeCount
        )

        let mixedResult = Paster.restore(
            mixedSnapshot, ifUnchangedSince: pasteboard.changeCount, to: pasteboard
        )
        guard case .restored = mixedResult else {
            return XCTFail("expected mixed snapshot to restore sanitized content, got \(mixedResult)")
        }
        XCTAssertEqual(pasteboard.string(forType: .string), "safe-text")
        XCTAssertNil(pasteboard.data(forType: NSPasteboard.PasteboardType(disallowedType)))

        let beforeRejected = pasteboard.changeCount
        let disallowedOnly = Paster.PasteboardSnapshot(
            payload: [[disallowedType: Data([0x01, 0x02, 0x03])]],
            changeCount: beforeRejected
        )
        let rejectedResult = Paster.restore(
            disallowedOnly, ifUnchangedSince: beforeRejected, to: pasteboard
        )
        XCTAssertEqual(rejectedResult, .failed(.incompatiblePayload(index: 0)))
        XCTAssertEqual(pasteboard.changeCount, beforeRejected)
        XCTAssertEqual(pasteboard.string(forType: .string), "safe-text")
    }

    func testPasterSnapshotDropsTIFFWhenPNGIsPresentAndRespectsByteCap() throws {
        let image = try makeTestCGImage(width: 4, height: 4)
        let pngData = try XCTUnwrap(ClipImageCodec.encode(image, as: UTType.png.identifier))
        let tiffData = try XCTUnwrap(ClipImageCodec.encode(image, as: UTType.tiff.identifier))

        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(pngData, forType: .png))
        XCTAssertTrue(item.setData(tiffData, forType: .tiff))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))

        let imageSnapshot = Paster.snapshot(pasteboard)
        XCTAssertEqual(imageSnapshot.payload.count, 1)
        XCTAssertEqual(imageSnapshot.payload[0][UTType.png.identifier], pngData)
        XCTAssertNil(
            imageSnapshot.payload[0][UTType.tiff.identifier],
            "snapshot must drop redundant TIFF when PNG is offered on the same item"
        )

        // Exceeds the 20 MiB snapshot byte cap: high-priority plain text survives, oversized PNG is dropped.
        let oversizedPNG = Data(repeating: 0x2A, count: 21 * 1024 * 1024)
        let cappedItem = NSPasteboardItem()
        XCTAssertTrue(cappedItem.setData(Data("kept".utf8), forType: .string))
        XCTAssertTrue(cappedItem.setData(oversizedPNG, forType: .png))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([cappedItem]))

        let cappedSnapshot = Paster.snapshot(pasteboard)
        XCTAssertEqual(cappedSnapshot.payload.count, 1)
        XCTAssertEqual(
            cappedSnapshot.payload[0][UTType.utf8PlainText.identifier], Data("kept".utf8)
        )
        XCTAssertNil(cappedSnapshot.payload[0][UTType.png.identifier])
        XCTAssertLessThanOrEqual(
            ClipPayloadCoder.byteSize(cappedSnapshot.payload), 20 * 1024 * 1024
        )
    }

    // MARK: - ClipboardVault index commit integrity

    func testClipboardVaultRejectsMiddleByteMutationBetweenBeginAndCompleteIndexCommit() throws {
        let provider = EphemeralClipboardVaultKeyProvider(
            scope: "commit-mutation-\(UUID().uuidString)"
        )
        let vault = ClipboardVault(provider: provider)
        XCTAssertEqual(vault.prepare(library: .empty), .ready)
        try vault.finalizeInitialization()

        var plaintext = Data(repeating: 0x41, count: 256)
        try vault.beginIndexCommit(epoch: 1, plaintext: plaintext)

        // Mutate middle bytes while keeping length, head, and tail identical.
        plaintext[128] ^= 0xFF
        XCTAssertThrowsError(try vault.completeIndexCommit(epoch: 1, plaintext: plaintext)) { error in
            XCTAssertEqual(error as? ClipboardVaultError, .indexCommitMismatch)
        }

        // The original unmutated bytes still commit cleanly for epoch 1.
        let untouched = Data(repeating: 0x41, count: 256)
        XCTAssertNoThrow(try vault.completeIndexCommit(epoch: 1, plaintext: untouched))
        let expectationAfterCommit = vault.indexExpectation()
        XCTAssertEqual(expectationAfterCommit.committedEpoch, 1)
        XCTAssertEqual(
            expectationAfterCommit.committedHash, ClipboardVault.plaintextHash(untouched)
        )
        XCTAssertNil(expectationAfterCommit.pendingEpoch)
        XCTAssertNil(expectationAfterCommit.pendingHash)

        // Exact CoW match on a normal commit succeeds cleanly too.
        let epochTwoPlaintext = Data(repeating: 0x42, count: 512)
        try vault.beginIndexCommit(epoch: 2, plaintext: epochTwoPlaintext)
        XCTAssertNoThrow(try vault.completeIndexCommit(epoch: 2, plaintext: epochTwoPlaintext))
        XCTAssertEqual(vault.indexExpectation().committedEpoch, 2)
    }

    // MARK: - ClipImageCodec truncated PNG rejection

    func testClipImageCodecRejectsTruncatedPNGAndFallsBackToValidSibling() throws {
        let cgImage = try makeTestCGImage(width: 8, height: 8)
        let validPNG = try XCTUnwrap(ClipImageCodec.encode(cgImage, as: UTType.png.identifier))
        let validJPEG = try XCTUnwrap(ClipImageCodec.encode(cgImage, as: UTType.jpeg.identifier))

        // 8-byte PNG signature + 25-byte IHDR chunk: valid header prefix, zero IDAT chunks.
        let truncatedPNG = Data(validPNG.prefix(33))
        XCTAssertNil(ClipImageCodec.decode(truncatedPNG))

        // Standalone truncated PNG must be rejected outright.
        XCTAssertNil(
            ClipImageCodec.augmentedPayload(
                [[UTType.png.identifier: truncatedPNG]],
                maximumTotalBytes: 1024 * 1024
            )
        )

        // With a valid JPEG sibling, truncated PNG must be discarded and replaced by a valid PNG.
        let mixedPayload: ClipPayload = [[
            UTType.png.identifier: truncatedPNG,
            UTType.jpeg.identifier: validJPEG,
        ]]
        let augmented = try XCTUnwrap(
            ClipImageCodec.augmentedPayload(mixedPayload, maximumTotalBytes: 1024 * 1024)
        )
        XCTAssertEqual(augmented.count, 1)
        XCTAssertEqual(augmented[0][UTType.jpeg.identifier], validJPEG)
        let synthesizedPNG = try XCTUnwrap(augmented[0][UTType.png.identifier])
        XCTAssertNotEqual(synthesizedPNG, truncatedPNG)
        let decodedSynthesized = try XCTUnwrap(ClipImageCodec.decode(synthesizedPNG))
        XCTAssertEqual(decodedSynthesized.pixelWidth, 8)
        XCTAssertEqual(decodedSynthesized.pixelHeight, 8)

        // `representation(from:requestedType:)` must also reject corrupt exact bytes and transcode.
        let transcodedPNG = try XCTUnwrap(
            ClipImageCodec.representation(from: mixedPayload, requestedType: UTType.png.identifier)
        )
        XCTAssertNotEqual(transcodedPNG, truncatedPNG)
        XCTAssertNotNil(ClipImageCodec.decode(transcodedPNG))
    }

    // MARK: - SensitiveClipboardPolicy large text & accuracy

    func testSensitiveClipboardPolicyHandlesLargeTextQuicklyAndAccurately() {
        let logChunk = "2026-12-28 INFO worker heartbeat status=ok latency=12ms request=abc123\n"
        let largeBody = String(repeating: logChunk, count: 2_000)
        XCTAssertGreaterThan(largeBody.utf8.count, 100_000)

        // >16 KB dump with an OTP-like line inside must skip OTP regex scanning and finish quickly.
        let largeWithOTPLikeText = "   \n" + largeBody + "Your verification code is 482193\n   "
        let started = CFAbsoluteTimeGetCurrent()
        let largeResult = SensitiveClipboardPolicy.classify(
            offeredTypes: [], text: largeWithOTPLikeText
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - started
        XCTAssertNil(largeResult)
        XCTAssertLessThan(elapsed, 0.25, "large text classification took too long: \(elapsed)s")

        // PEM private key embedded in a >100 KB string is still detected (including case-insensitively).
        let largeWithPEM = largeBody
            + "\n-----begin rsa private key-----\nMIIEowIBAAKCAQEA\n-----end rsa private key-----\n"
        XCTAssertEqual(
            SensitiveClipboardPolicy.classify(offeredTypes: [], text: largeWithPEM),
            .privateKey
        )

        // Short OTPs (with leading/trailing whitespace) remain accurately detected.
        XCTAssertEqual(
            SensitiveClipboardPolicy.classify(offeredTypes: [], text: "  \n验证码：482910\n  "),
            .oneTimeCode
        )
        XCTAssertEqual(
            SensitiveClipboardPolicy.classify(
                offeredTypes: [], text: "Your verification code is 482 193"
            ),
            .oneTimeCode
        )

        // High-entropy passwords (with surrounding whitespace) remain accurately detected.
        XCTAssertEqual(
            SensitiveClipboardPolicy.classify(offeredTypes: [], text: "  T1ght!Password#42 \n"),
            .password
        )
        XCTAssertNil(
            SensitiveClipboardPolicy.classify(
                offeredTypes: [], text: "  https://GitHub.com/OpenAI/gpt-5  "
            )
        )
    }

    // MARK: - Helpers

    private func makeTestCGImage(width: Int, height: Int) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw NSError(domain: "CorePipelineOptimizationTests", code: 1)
        }
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }
}
