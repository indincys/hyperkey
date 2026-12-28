import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import os

enum PanelFilter: String, CaseIterable, Identifiable {
    case all
    case pinned
    /// The batch queue, in the order it will be dispensed. Not a filter over kinds like
    /// the rest — see `ClipboardPanelModel.queueOrdered(_:)`.
    case queue
    case text
    case url
    case image
    case files

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "全部"
        case .pinned: return "收藏"
        case .queue: return "队列"
        case .text: return "文本"
        case .url: return "链接"
        case .image: return "图片"
        case .files: return "文件"
        }
    }

    var symbolName: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .pinned: return "star"
        case .queue: return "text.append"
        case .text: return "text.alignleft"
        case .url: return "link"
        case .image: return "photo"
        case .files: return "doc.on.doc"
        }
    }

    var kind: ClipKind? {
        switch self {
        case .all, .pinned, .queue: return nil
        case .text: return .text
        case .url: return .url
        case .image: return .image
        case .files: return .files
        }
    }
}

/// One discoverable advanced-search building block. Kept as data so insertion is
/// keyboard-testable and the view does not need to understand the query grammar.
struct PanelQuerySuggestion: Identifiable, Equatable {
    let token: String
    let title: String
    let detail: String

    var id: String { token }
}

/// VoiceOver copy used by the real header and its tests. Keeping it centralized prevents
/// a visible error from drifting away from what assistive technology announces.
enum PanelSearchAccessibility {
    static let fieldLabel = "搜索剪贴板历史"
    static let fieldHint = "可输入文字，或使用 app、type、before、after、is 等高级筛选条件"
    static let syntaxMenuLabel = "高级搜索语法和示例"
    static let syntaxMenuHint = "打开菜单可将筛选条件插入搜索框"
    static let loadingLabel = "正在准备剪贴板历史，结果就绪前不会显示为空"

    static func queryError(_ issue: ClipQueryParseError) -> String {
        "搜索语法错误，\(issue.localizedDescription)"
    }

    static func savedFilters(count: Int) -> String {
        "已保存筛选，共 \(count) 个"
    }
}

/// The seam between the panel's debounce state machine and the store's indexed search.
typealias ClipboardPanelSearchExecutor = (
    _ query: String, _ queuedIDs: Set<UUID>,
    _ completion: @escaping (Result<ClipSearchOutcome, ClipQueryParseError>) -> Void
) -> ClipSearchCancellationToken?

/// A preview's text, and whether it is all of it.
struct PreviewText {
    var body: String
    var truncated: Bool
    /// Precomputed once off the main thread when the preview payload is decoded so the
    /// card's footer never splits a 2,000-character string on every render pass.
    var lineCount: Int

    init(body: String, truncated: Bool, lineCount: Int? = nil) {
        self.body = body
        self.truncated = truncated
        self.lineCount = lineCount ?? Self.countLines(in: body)
    }

    private static func countLines(in body: String) -> Int {
        var count = 1
        for byte in body.utf8 where byte == 0x0A {
            count += 1
        }
        return count
    }
}

/// How much of a text entry a row can show, and whether that is all of it.
///
/// A text row shows the entry itself — as many wrapped lines of it as there are, up to
/// `lineLimit` — rather than a single fixed line. What the row cannot show is what the
/// preview card is for, and nothing else is: an entry that fits in three lines has
/// already been read in the list, so hovering it opens no card at all.
///
/// The two halves of that decision are made in different places — the row is limited by
/// the view, and the card is summoned by the controller — so both ask this, and it counts
/// the lines the same way the row itself would: by laying the text out. Estimating from
/// character counts was a dozen points out on the CJK and unbroken-word cases, which is
/// exactly where a row would have cut an entry off and the card would have declined to
/// show it.
enum ClipRowTextMetrics {
    /// The most lines a row ever shows of one entry. What the text looks like past this
    /// is what the preview card is for.
    static let lineLimit = 3

    /// The face the row draws a text entry in — see `ResultRow.content`.
    private static let rowFont = NSFont.systemFont(ofSize: 12.5)

    /// What the row spends its width on before any text: the list's and the row's own
    /// horizontal padding — the leading one wide enough to clear the kind stripe — the
    /// trailing badges, the 12pt gap before them, and a little slack for the scroll
    /// view. There is no gutter in it any more: rows gave up their leading mark for a
    /// stripe of colour, and the text column took the width back.
    static let rowChromeWidth: CGFloat = 115

    /// How wide the text column is inside a panel of `panelWidth`, which is what the
    /// controller's half of the decision has to work from.
    ///
    /// A few points narrow when the scroll view takes its scroller's width, which errs
    /// towards showing the card.
    static func textWidth(inPanelWidth panelWidth: CGFloat) -> CGFloat {
        max(0, panelWidth - rowChromeWidth)
    }

    /// Record-keyed lookup used by rows and the preview controller so the cache keys by
    /// `(record.id, record.digest, Int(width))` instead of hashing and retaining 400-char
    /// preview strings in memory.
    static func lineCount(for record: ClipRecord, text: String, width: CGFloat) -> Int {
        let bucket = width.isFinite ? Int(width.rounded()) : 0
        let key = RecordLineCountKey(
            id: record.id, digest: record.digest, width: bucket
        )
        lineCountLock.lock()
        let known = recordLineCounts[key]
        lineCountLock.unlock()
        if let known { return known }

        let count = measuredLineCount(text, width: width)
        lineCountLock.lock()
        if recordLineCounts.count >= 1024 { recordLineCounts.removeAll(keepingCapacity: true) }
        recordLineCounts[key] = count
        lineCountLock.unlock()
        return count
    }

    /// How many lines `text` wraps to in a column `width` wide.
    ///
    /// Laid out, not counted from character widths: the framesetter wraps the same way
    /// the row's `Text` does, so the count is the row's own answer rather than an
    /// approximation of it. The height it reports is exactly the number of line boxes
    /// times one line box — measured at 15.0pt for a whole range of CJK, Latin and
    /// unbroken-word samples — so rounding that quotient is the count, not an estimate.
    static func lineCount(_ text: String, width: CGFloat) -> Int {
        let bucket = width.isFinite ? Int(width.rounded()) : 0
        let key = LineCountKey(text: text, width: bucket)
        lineCountLock.lock()
        let known = lineCounts[key]
        lineCountLock.unlock()
        if let known { return known }

        let count = measuredLineCount(text, width: width)
        lineCountLock.lock()
        if lineCounts.count >= 256 { lineCounts.removeAll(keepingCapacity: true) }
        lineCounts[key] = count
        lineCountLock.unlock()
        return count
    }

    static func clearCache() {
        lineCountLock.lock()
        recordLineCounts.removeAll(keepingCapacity: false)
        lineCounts.removeAll(keepingCapacity: false)
        lineCountLock.unlock()
    }

    private struct RecordLineCountKey: Hashable {
        let id: UUID
        let digest: String
        let width: Int
    }

    private struct LineCountKey: Hashable {
        let text: String
        let width: Int
    }

    /// Locked rather than confined: every caller today is on the main thread, but this
    /// is a static and nothing about its signature says so.
    private static let lineCountLock = NSLock()
    private static var recordLineCounts: [RecordLineCountKey: Int] = [:]
    private static var lineCounts: [LineCountKey: Int] = [:]

    private static func measuredLineCount(_ text: String, width: CGFloat) -> Int {
        let unwrapped = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !unwrapped.isEmpty, width > 0 else { return 1 }
        let attributed = NSAttributedString(string: text, attributes: [.font: rowFont])
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        var fit = CFRange()
        let measured = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: 0),
            nil,
            CGSize(width: width, height: .greatestFiniteMagnitude),
            &fit
        )
        // Every line the framesetter reports is one line box tall, so the height is the
        // count times that box — and `lineHeight` is the box, computed rather than
        // hard-coded because it moves with the system's text-size settings.
        let height = rowFont.ascender - rowFont.descender + rowFont.leading
        guard height > 0 else { return 1 }
        return max(1, Int((measured.height / height).rounded()))
    }

    /// Whether an entry this long needs the preview card to be read at all.
    static func needsPreview(_ text: String, width: CGFloat) -> Bool {
        lineCount(text, width: width) > lineLimit
    }

    /// Whether the entry is laid out on more lines than a row ever shows.
    ///
    /// The other way a row can fail to say what an entry is. A row draws the *preview*
    /// line, which has had every run of whitespace — line breaks included — squeezed to
    /// one space, so sixteen names on sixteen lines are sixty-one characters that fit in
    /// three and, by the measure above, an entry the row has finished saying. It has
    /// said the words. What it could not say is that they were a list, and that is the
    /// part the card is for.
    ///
    /// Asked of the entry's own text, which the record does not carry: the controller
    /// reads it once the pointer has settled — see `ClipboardPanelController`.
    static func hidesLineBreaks(_ body: String) -> Bool {
        var lines = 0
        for line in body.split(whereSeparator: \.isNewline)
        where line.contains(where: { !$0.isWhitespace }) {
            lines += 1
            if lines > lineLimit { return true }
        }
        return false
    }

    /// Whether pointing at this entry should open the card.
    ///
    /// Everything except text always does: a row shows a picture as a thumbnail, a link
    /// as its path, a colour as a swatch, and the card is where the whole of each is.
    /// Text is the one kind a row can finish on its own, so it is the one kind that is
    /// asked how long it is.
    static func needsPreview(_ record: ClipRecord, panelWidth: CGFloat) -> Bool {
        switch record.kind {
        case .text, .richText:
            return lineCount(
                for: record, text: record.preview, width: textWidth(inPanelWidth: panelWidth)
            ) > lineLimit
        default:
            return true
        }
    }
}

/// Everything one read of an entry's payload yields for the preview pane.
///
/// The two halves used to be fetched by two calls, which meant two `Data(contentsOf:)`
/// and two plist decodes of the same file for every styled row the pointer crossed.
struct ClipPreviewLoad {
    var text: PreviewText?
    /// The RTF bytes, for the entries that are styled and small enough to render.
    var rich: Data?
    /// Cached styled rendering produced once on the main thread so revisiting a styled
    /// entry never re-runs `NSAttributedString(rtf:)`.
    var renderedRich: ClipRichText.Rendered?
    var didRenderRich = false
}

/// A failed paste translated into language the panel can act on.
///
/// `ClipboardOperationResult` deliberately stays an exact account of the transaction.
/// This is its presentation counterpart: it counts per-item failures for the user and
/// says whether System Settings is a useful way out, without making the SwiftUI layer
/// understand pasteboard or Core Graphics errors.
struct ClipboardPasteIssue: Equatable {
    let title: String
    let detail: String
    let offersAccessibilitySettings: Bool
    let offersSkipInvalid: Bool

    init(
        title: String, detail: String, offersAccessibilitySettings: Bool,
        offersSkipInvalid: Bool = false
    ) {
        self.title = title
        self.detail = detail
        self.offersAccessibilitySettings = offersAccessibilitySettings
        self.offersSkipInvalid = offersSkipInvalid
    }

    static func make(from result: ClipboardOperationResult) -> ClipboardPasteIssue? {
        guard let failure = result.failure else { return nil }

        switch failure {
        case .accessibilityPermissionDenied:
            return ClipboardPasteIssue(
                title: "无法粘贴：需要辅助功能权限",
                detail: "内容和选择都已保留。打开系统设置并允许 Hyper 控制电脑，然后回到这里重新粘贴。",
                offersAccessibilitySettings: true
            )
        case .preflightFailed:
            var missingPayload = 0
            var oversized = 0
            var missingRecord = 0
            var incompatible = 0
            var ready = 0
            for item in result.items {
                switch item.state {
                case .ready, .completed:
                    ready += 1
                case .failed(let itemFailure):
                    switch itemFailure {
                    case .missingPayload: missingPayload += 1
                    case .oversized: oversized += 1
                    case .missingRecord: missingRecord += 1
                    }
                case .failedPreflight(.incompatiblePayload):
                    incompatible += 1
                }
            }
            let failed = missingPayload + oversized + missingRecord + incompatible
            var reasons: [String] = []
            if missingPayload > 0 { reasons.append("缺失内容 " + String(missingPayload) + " 条") }
            if oversized > 0 { reasons.append("超过大小限制 " + String(oversized) + " 条") }
            if missingRecord > 0 { reasons.append("队列记录缺失 " + String(missingRecord) + " 条") }
            if incompatible > 0 {
                reasons.append("格式不兼容、无法合并为文本 " + String(incompatible) + " 条")
            }
            let total = max(result.items.count, failed)
            let count = total > 0
                ? "所选 " + String(total) + " 条中有 " + String(failed) + " 条不可用"
                : "所选内容不可用"
            let reason = reasons.isEmpty ? "内容无法读取" : reasons.joined(separator: "，")
            return ClipboardPasteIssue(
                title: "未粘贴：" + count,
                detail: reason + "。默认整批已取消，未粘贴任何条目；选择仍保留。",
                offersAccessibilitySettings: false,
                offersSkipInvalid: ready > 0 && failed > 0
            )
        case .targetUnavailable:
            return ClipboardPasteIssue(
                title: "未粘贴：目标应用不可用",
                detail: "内容和选择都已保留。重新打开目标应用或切回要粘贴的位置后再试。",
                offersAccessibilitySettings: false
            )
        case .pasteboardWrite(let placement):
            let reason: String
            switch placement {
            case .emptyPayload: reason = "这条记录没有可写入的数据"
            case .plainTextUnavailable: reason = "这条记录没有可用的纯文本格式"
            case .incompatiblePayload(let index):
                reason = "第 " + String(index + 1) + " 条内容无法合并为文本"
            case .pasteboardRejected: reason = "系统剪贴板拒绝了这次写入"
            }
            return ClipboardPasteIssue(
                title: "未粘贴：无法准备剪贴板",
                detail: reason + "。原剪贴板未被当作成功处理，选择仍保留，可调整后重试。",
                offersAccessibilitySettings: false
            )
        case .eventDelivery:
            return ClipboardPasteIssue(
                title: "未粘贴：系统未能发送粘贴指令",
                detail: "内容和选择都已保留。确认辅助功能权限仍然开启，并回到目标应用后重试。",
                offersAccessibilitySettings: true
            )
        case .operationInProgress:
            return ClipboardPasteIssue(
                title: "暂时无法粘贴：上一项仍在处理",
                detail: "当前内容和选择都已保留。等待上一项完成后再试。",
                offersAccessibilitySettings: false
            )
        case .emptySelection:
            return ClipboardPasteIssue(
                title: "没有可粘贴的内容",
                detail: "请选择至少一条完整记录后再试。",
                offersAccessibilitySettings: false
            )
        }
    }
}

// MARK: - Grouping

/// The bands the list is divided into.
///
/// Purely a drawing decision: the headers are inserted *inside* the same `ForEach` that
/// walks `results`, so a row's index in the flat array — which is what the selection,
/// the keyboard navigation and ⌘1-9 all speak in — is untouched by them. Which row opens
/// which band is worked out here rather than in the view: a `body` that asked per row
/// would run a calendar lookup for every visible row of every frame of a hover.
private enum ClipGroup {
    case pinned
    case today
    case yesterday
    case thisWeek
    case earlier

    var title: String {
        switch self {
        case .pinned: return "收藏"
        case .today: return "今天"
        case .yesterday: return "昨天"
        case .thisWeek: return "本周"
        case .earlier: return "更早"
        }
    }
}

/// The three instants that decide which band a date falls in.
///
/// Built once per list rather than once per row. `Calendar.current` alone is a lookup,
/// and `isDateInToday` and `dateInterval(of:)` do real work each time they are asked;
/// reduced to three comparisons against dates worked out up front, classifying a
/// thousand rows costs nothing worth measuring.
private struct ClipGroupBounds {
    let todayStart: Date
    let yesterdayStart: Date
    let weekStart: Date

    init(now: Date) {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        todayStart = today
        yesterdayStart = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        // The current calendar week, which is what the label promises — a rolling seven
        // days would file last Sunday under 本周 on a Monday morning.
        weekStart = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? today
    }

    /// Pinned entries sort above everything else regardless of age, so they are a band
    /// of their own rather than being scattered through the days they were copied on.
    func group(of record: ClipRecord) -> ClipGroup {
        if record.pinned { return .pinned }
        let date = record.createdAt
        if date >= todayStart { return .today }
        if date >= yesterdayStart { return .yesterday }
        if date >= weekStart { return .thisWeek }
        return .earlier
    }
}

// MARK: - List layout

/// One drawable unit of the list: a row, or a grid of them.
///
/// The list is still an array of records indexed from zero — the selection, ⌘1-9, the
/// drop targets and every test speak in those indices, and none of them learn anything
/// new here. This is only how the rows are *arranged*: a run of pictures long enough to
/// fill a line is drawn as a contact sheet instead of as a column of near-identical
/// stripes, which is the single biggest thing the redesign buys. Everything else is a
/// row, exactly as before.
enum ClipPanelBlock: Identifiable, Equatable {
    case row(Int)
    /// Half-open, in the same indices as `results`.
    case grid(Range<Int>)

    /// The first row in the block, which is also where its group header goes and what
    /// makes the block identifiable across rebuilds.
    var start: Int {
        switch self {
        case .row(let index): return index
        case .grid(let range): return range.lowerBound
        }
    }

    var indices: Range<Int> {
        switch self {
        case .row(let index): return index..<(index + 1)
        case .grid(let range): return range
        }
    }

    var id: Int { start }

    var isGrid: Bool {
        if case .grid = self { return true }
        return false
    }
}

enum ClipPanelLayout {
    /// How many thumbnails a grid line holds. Three at every panel width: the prototype's
    /// proportion, and the one that keeps a 4:3 thumbnail large enough to recognise a
    /// screenshot by at 360pt.
    static let gridColumns = 3

    /// The shortest run of pictures worth folding into a grid. One full line: fewer than
    /// that and the contact sheet would be mostly empty space where three ordinary rows
    /// would have said more.
    static let minimumGridRun = gridColumns

    /// The most pictures one block may hold: four lines of thumbnails.
    ///
    /// A block is the unit the lazy stack virtualises by, and a `.grid` materialises
    /// every cell inside it — `ImageGridBlock` is a `ForEach` over the whole range, with
    /// a thumbnail, a marquee overlay and a row's worth of gestures per cell. A history
    /// of two hundred screenshots therefore folded into *one* block, and the list
    /// scrolled a two-hundred-cell view: `LazyVStack` had exactly one child and nothing
    /// left to be lazy about. Capping the run puts the virtualisation back — a long run
    /// becomes several consecutive sheets, drawn identically, and only the ones on
    /// screen are built.
    ///
    /// A multiple of `gridColumns` on purpose, so a split never falls mid-line and the
    /// sheets stack into what still reads as one grid.
    static let maxGridRun = gridColumns * 4

    /// The largest a sheet may actually come out, once a short tail has been folded back
    /// into it.
    ///
    /// Cutting strictly at `maxGridRun` left thirteen pictures as a sheet of twelve
    /// followed by *one full-width picture row* — the seam was visible, and the odd row
    /// out was drawn in a completely different shape from the twelve above it. A tail
    /// shorter than one line is therefore kept in the sheet before it instead, which
    /// costs at most two extra lines of thumbnails in one block.
    static let largestGridRun = maxGridRun + minimumGridRun - 1

    /// Rows are grouped only while they are *adjacent, of the same kind, and inside the
    /// same band* — a grid that swallowed the 今天/昨天 boundary would put its header on
    /// the wrong pictures. Everything else falls through to a row of its own.
    static func blocks(
        results: [ClipRecord], headers: [Int: String], collapseImages: Bool = true
    ) -> [ClipPanelBlock] {
        var blocks: [ClipPanelBlock] = []
        var index = 0
        while index < results.count {
            guard collapseImages, results[index].kind == .image else {
                blocks.append(.row(index))
                index += 1
                continue
            }
            var end = index + 1
            while end < results.count, results[end].kind == .image, headers[end] == nil {
                end += 1
            }
            if end - index >= minimumGridRun {
                // Cut into sheets of at most `maxGridRun`, except where what is left
                // would be a tail too short to be a sheet of its own — that goes into
                // this one. Every block still starts at a real row, which is its identity
                // across rebuilds; see `ClipPanelBlock`.
                var cursor = index
                while cursor < end {
                    let remaining = end - cursor
                    let take = remaining <= largestGridRun ? remaining : maxGridRun
                    blocks.append(.grid(cursor..<(cursor + take)))
                    cursor += take
                }
            } else {
                for row in index..<end { blocks.append(.row(row)) }
            }
            index = end
        }
        return blocks
    }

    /// Which block a row belongs to. Binary search over monotonically ordered blocks.
    static func block(containing index: Int, in blocks: [ClipPanelBlock]) -> ClipPanelBlock? {
        guard let position = blockIndex(containing: index, in: blocks) else { return nil }
        return blocks[position]
    }

    private static func blockIndex(containing index: Int, in blocks: [ClipPanelBlock]) -> Int? {
        var low = 0
        var high = blocks.count - 1
        while low <= high {
            let mid = low + (high - low) / 2
            let range = blocks[mid].indices
            if index < range.lowerBound {
                high = mid - 1
            } else if index >= range.upperBound {
                low = mid + 1
            } else {
                return mid
            }
        }
        return nil
    }

    /// The whole run of pictures a row is part of, across the blocks it was cut into.
    ///
    /// The cap above is a drawing decision and must not be a *keyboard* decision: ↑↓
    /// inside a contact sheet move a line, and a line that happened to be the last one
    /// of a block should still be followed by the line under it rather than by whatever
    /// "leave the sheet" would mean. So navigation asks for the run, which stitches
    /// adjacent sheets back together — but only where the layout itself would have
    /// merged them. Two sheets separated by a band header are two sheets: the header is
    /// what broke the run in the first place, and stepping across it is leaving one.
    static func gridRun(
        containing index: Int, in blocks: [ClipPanelBlock], headers: [Int: String] = [:]
    ) -> Range<Int>? {
        guard let position = blockIndex(containing: index, in: blocks),
              blocks[position].isGrid
        else { return nil }
        var lower = position
        while lower > 0, blocks[lower - 1].isGrid,
              blocks[lower - 1].indices.upperBound == blocks[lower].indices.lowerBound,
              headers[blocks[lower].indices.lowerBound] == nil {
            lower -= 1
        }
        var upper = position
        while upper + 1 < blocks.count, blocks[upper + 1].isGrid,
              blocks[upper].indices.upperBound == blocks[upper + 1].indices.lowerBound,
              headers[blocks[upper + 1].indices.lowerBound] == nil {
            upper += 1
        }
        return blocks[lower].indices.lowerBound..<blocks[upper].indices.upperBound
    }
}

/// Whether the panel has ever introduced itself, remembered across launches.
///
/// `UserDefaults` rather than the app's own configuration file, which is the only other
/// place this could live. That file is a document the user is invited to open and edit,
/// and every line in it is a decision someone made; this is a single bit of "has this
/// already happened", which is nobody's setting and would only be clutter there. The
/// bundle identifier is fixed, so the standard suite is a stable place to keep it.
enum ClipboardOnboarding {
    private static let key = "clipboardOnboardingShown"

    static var shouldShow: Bool { !UserDefaults.standard.bool(forKey: key) }

    /// Marked the moment the overlay goes up rather than when it is dismissed. A panel
    /// closed by clicking away dismisses nothing, and a first-run card that came back on
    /// every opening until it was clicked would be the opposite of "once".
    static func markShown() { UserDefaults.standard.set(true, forKey: key) }
}

/// The panel's wall clock, as its own observable object.
///
/// One published date, observed by exactly the view that shows a relative time — the
/// preview card's footer. It is a separate object rather than a property on the model
/// because of what "published" costs: on the model, a tick invalidates the panel, the
/// list, every visible row and the header. Here it invalidates a footer.
final class PanelClock: ObservableObject {
    @Published private(set) var now: Date

    init(now: Date = Date()) { self.now = now }

    func advance(to date: Date) {
        guard date != now else { return }
        now = date
    }
}

/// Isolated visibility state for `ClipboardPreviewView`, analogous to `PanelClock`.
/// Observed only by the preview window so toggling card visibility never invalidates
/// the main list or consumes `ClipboardPanelModel` publish budgets.
final class PreviewWindowState: ObservableObject {
    @Published private(set) var isShowing: Bool

    init(isShowing: Bool = false) {
        self.isShowing = isShowing
    }

    func setShowing(_ showing: Bool) {
        guard isShowing != showing else { return }
        isShowing = showing
    }
}

// MARK: - Row presentation

/// Everything a row draws that follows from its *record* rather than from its state.
///
/// These were computed properties on `ResultRow`, which meant every one of them was
/// worked out again for every visible row on every pass the panel made — and the pointer
/// walking the list makes one per row crossed. A link row cost three separate `URL`
/// parses of its own text each time: the host for the chip at the end, the host again to
/// take the path apart, and the host a third time for the letter in the favicon plate. A
/// file row cost four `NSString` path operations.
///
/// None of it can change unless the record does, so it is worked out once per published
/// list and carried with it — see `ClipboardPanelModel.publish`. Rows whose digest has
/// not moved keep the value they already had, so a rebuild for an unrelated reason costs
/// a dictionary lookup a row.
struct RowPresentation: Equatable {
    /// The digest this was derived from, which is how a rebuild knows it is still good.
    var digest: String

    /// The row's one line: a file's own name, a link's path after the host, or the
    /// stored preview line.
    var displayTitle: String

    /// The host, for the chip at the end of a link row, or nothing where the entry is
    /// not a link.
    var linkHost: String?
    /// The letter in a link row's favicon plate.
    var faviconLetter: String

    var fileName: String
    /// One component, not the whole path — the path in full is in the preview card.
    var fileFolder: String?
    /// What the coloured plate says.
    var fileExtension: String

    /// What VoiceOver reads about the entry itself: what kind of thing it is, what it
    /// says, and where it came from. The parts that depend on the row's *state* — its
    /// queue position, its match note, whether it is ticked — are added by the row.
    var spokenPrefix: String

    /// How long ago it was copied, spoken.
    ///
    /// Only worked out when VoiceOver is actually running. It is the one derived value
    /// that goes stale on its own, so keeping it current means rebuilding the list on a
    /// timer — which is a full panel invalidation every thirty seconds for a string that,
    /// with VoiceOver off, nothing will ever read. See `ClipboardPanelModel.tickClock`.
    var spokenTime: String?

    /// Works one out from scratch. `now` is nil where the age is not going to be read.
    static func make(_ record: ClipRecord, now: Date?) -> RowPresentation {
        let host = record.kind == .url ? Self.host(of: record.preview) : nil
        let firstPath = record.kind == .files ? Self.firstPath(of: record.preview) : ""

        var spoken: [String] = [record.kind.label, record.preview]
        if let name = record.sourceName, !name.isEmpty { spoken.append(name) }

        let fileName = record.kind == .files
            ? Self.fileName(firstPath, fileCount: record.fileCount) : ""

        let title: String
        switch record.kind {
        case .files: title = fileName
        case .url: title = Self.path(of: record.preview, host: host) ?? record.preview
        default: title = record.preview
        }

        return RowPresentation(
            digest: record.digest,
            displayTitle: title,
            linkHost: host,
            faviconLetter: record.kind == .url
                ? Self.faviconLetter(host: host, preview: record.preview) : "@",
            fileName: fileName,
            fileFolder: record.kind == .files ? Self.folder(of: firstPath) : nil,
            fileExtension: record.kind == .files
                ? Self.fileExtension(firstPath, fileCount: record.fileCount) : "FILE",
            spokenPrefix: spoken.joined(separator: "，"),
            spokenTime: now.map { ClipRecord.relativeTime(from: record.createdAt, to: $0) }
        )
    }

    /// The host, without the `www.` nobody reads. Parsed from the stored preview line,
    /// which for a URL entry *is* the URL.
    private static func host(of preview: String) -> String? {
        guard let host = URL(string: preview.trimmingCharacters(in: .whitespacesAndNewlines))?.host
        else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// The path and query of a link, or nothing where there is no more to it than the
    /// host — a bare domain has to keep showing the domain.
    private static func path(of preview: String, host: String?) -> String? {
        guard let host else { return nil }
        let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: host) else { return nil }
        let rest = trimmed[range.upperBound...]
        let cleaned = rest == "/" ? "" : String(rest)
        guard !cleaned.isEmpty else { return nil }
        return cleaned.removingPercentEncoding ?? cleaned
    }

    /// The host's first letter is what a real favicon would most often be showing
    /// anyway, and it is one that always renders.
    private static func faviconLetter(host: String?, preview: String) -> String {
        guard let initial = (host ?? preview).first(where: { $0.isLetter || $0.isNumber })
        else { return "@" }
        return String(initial).uppercased()
    }

    /// The first path in a file entry, which is the one the row is named after.
    private static func firstPath(of preview: String) -> String {
        preview.split(separator: "\n").first.map(String.init) ?? preview
    }

    private static func fileName(_ path: String, fileCount: Int?) -> String {
        let name = (path as NSString).lastPathComponent
        let extra = (fileCount ?? 1) - 1
        return extra > 0 ? "\(name) 等 \(extra + 1) 个" : name
    }

    private static func folder(of path: String) -> String? {
        let folder = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        return folder.isEmpty ? nil : folder
    }

    private static func fileExtension(_ path: String, fileCount: Int?) -> String {
        let ext = (path as NSString).pathExtension.uppercased()
        if !ext.isEmpty { return String(ext.prefix(4)) }
        return (fileCount ?? 1) > 1 ? "\(fileCount ?? 0)" : "FILE"
    }
}

/// Everything one search answer says *about* the rows it returned.
///
/// One value rather than four published properties, for the same reason the list itself
/// became one: they are all written together, by the same answer, and every separate
/// write was a full invalidation of the panel and a re-derivation of the preview
/// window's frame. They are also read together — a row asks for the terms, its context
/// and its match note in the same body — so a state where two of them describe different
/// searches is a row highlighting one query with another query's evidence.
struct SearchPresentation: Equatable {
    /// The terms the results were matched by. Not what is in the field right now.
    var terms: [String] = []
    /// Rows whose only hit is past the end of their preview, mapped to a snippet of the
    /// text around it.
    var contexts: [UUID: String] = [:]
    var explanations: [UUID: [ClipSearchMatchExplanation]] = [:]
    /// How many rows each pill would show under the query in the field.
    var counts: [PanelFilter: Int] = [:]
}

/// State for the panel. Recomputes the visible list whenever the query, the filter or
/// the underlying history changes, and keeps the selection pinned to a sensible row.
final class ClipboardPanelModel: ObservableObject {
    /// Suppresses `query.didSet` re-entry during `reset()` so `show()` runs at most one
    /// synchronous `refresh(resettingSelection:)`.
    private var suppressQueryDidSet = false

    @Published var query = "" {
        didSet {
            guard query != oldValue else { return }
            guard !suppressQueryDidSet else { return }
            if let activeSmartFilterID,
               smartFilters.first(where: { $0.id == activeSmartFilterID })?.query != query {
                self.activeSmartFilterID = nil
            }
            pendingSearch?.cancel()
            pendingSearch = nil
            activeSearch?.cancel()
            activeSearch = nil
            searchToken &+= 1
            do {
                _ = try ClipQueryParser.parse(query)
                setQueryIssue(nil)
            } catch let issue as ClipQueryParseError {
                setQueryIssue(issue)
                setSearchLoading(false)
                return
            } catch {
                setQueryIssue(ClipQueryParseError(position: 0, message: error.localizedDescription))
                setSearchLoading(false)
                return
            }
            scheduleSearch()
        }
    }
    @Published var filter: PanelFilter = .all {
        didSet {
            guard filter != oldValue else { return }
            refresh(resettingSelection: true)
        }
    }
    /// The visible list, its bands and its arrangement — as one value.
    ///
    /// These three were three `@Published` properties, and that was a crash. They have
    /// to agree: a block indexes into the records, and a band header is keyed to a row's
    /// position in them. Publishing them separately meant SwiftUI could — and did — run
    /// a render between two of the writes, with a contact sheet spanning rows 0…5 of a
    /// list that had just become three files long. Switching to the 文件 tab took the
    /// application out.
    ///
    /// One value cannot be observed half-written. Everything below still reads
    /// `results`, `groupHeaders` and `blocks` exactly as before; only the writes had to
    /// become a single assignment. The view clamps as well — see `ResultList` — because
    /// an invariant worth having is worth having twice.
    ///
    /// It has since taken in everything else one search answer produces. Not for
    /// correctness this time but for cost: `apply` wrote seven published properties in a
    /// row, and each of those was a full invalidation of the panel and a re-derivation of
    /// the preview window's frame — seven of each, for one answer to one question.
    struct LaidOutBlock: Equatable {
        let block: ClipPanelBlock
        let id: UUID
    }

    struct PanelList: Equatable {
        var records: [ClipRecord] = []
        /// Row index → the title of the band that row opens.
        var headers: [Int: String] = [:]
        var blocks: [ClipPanelBlock] = []
        /// Pre-clamped blocks paired with the stable record identity of their first row,
        /// computed once on publish instead of inside `ResultList.body` on every hover.
        var laidOut: [LaidOutBlock] = []
        /// O(1) lookup from record id to its index in `records`.
        var indexByID: [UUID: Int] = [:]
        /// Record IDs currently placed inside a contact-sheet `.grid` block.
        var gridRecordIDs: Set<UUID> = []
        /// What this list is the answer to — see `SearchPresentation`.
        var search = SearchPresentation()
        /// Non-nil only while VoiceOver is running so a clock tick or VoiceOver toggle
        /// triggers a list update for spoken ages without disturbing non-VoiceOver lists.
        var spokenTimeTick: Date?

        static let empty = PanelList()
    }

    @Published private(set) var list = PanelList.empty

    private struct CachedPresentation {
        var presentation: RowPresentation
        var createdAt: Date
        var spokenTimeTick: Date?
    }

    /// Lazy, non-published per-record presentation cache so publishing a 1,000-row list
    /// never eagerly parses URLs, paths, or VoiceOver prefixes for off-screen rows.
    private var presentationCache: [UUID: CachedPresentation] = [:]

    var results: [ClipRecord] { list.records }
    /// How many rows each pill would show under the query in the field — the number the
    /// pill wears. Worked out once per search rather than per pill; see `refresh`.
    var filterCounts: [PanelFilter: Int] { list.search.counts }
    /// What a row draws that its record alone decides, computed lazily on first demand
    /// and cached by record id + digest.
    func presentation(for record: ClipRecord) -> RowPresentation {
        let currentTick: Date? = voiceOverEnabled ? clockTick : nil
        if var cached = presentationCache[record.id],
           cached.presentation.digest == record.digest {
            if cached.createdAt != record.createdAt || cached.spokenTimeTick != currentTick {
                cached.presentation.spokenTime = currentTick.map {
                    ClipRecord.relativeTime(from: record.createdAt, to: $0)
                }
                cached.createdAt = record.createdAt
                cached.spokenTimeTick = currentTick
                presentationCache[record.id] = cached
            }
            return cached.presentation
        }
        let built = RowPresentation.make(record, now: currentTick)
        if presentationCache.count >= 2048 {
            presentationCache.removeAll(keepingCapacity: true)
        }
        presentationCache[record.id] = CachedPresentation(
            presentation: built, createdAt: record.createdAt, spokenTimeTick: currentTick
        )
        return built
    }
    @Published var selectedIndex = 0
    @Published private(set) var checked: Set<UUID> = [] {
        didSet {
            guard checked != oldValue else { return }
            rebuildCheckedOrdinals()
        }
    }
    /// Where each ticked row sits in the order the batch will be acted on.
    ///
    /// Worked out once whenever the ticks or the list change, rather than per row per
    /// frame. `checkedOrdinal(of:)` walked the whole list to count up to one row, and
    /// every cell of a contact sheet asked it — so a ⌘-drag across a sheet of thirty
    /// pictures was thirty walks of thirty rows on every frame of the drag. It is one
    /// walk now, and the cells read a dictionary.
    private(set) var checkedOrdinals: [UUID: Int] = [:]
    @Published private(set) var queueCount = 0
    /// The queue as a set, so a row can ask whether it is in it without walking the
    /// whole order — which the list did once per row per frame.
    @Published private(set) var queuedIDs: Set<UUID> = []
    /// Row index → the title of the band that row opens, or nothing when it continues
    /// the band above. Worked out once per list rather than in the view — see
    /// `ClipGroupBounds`.
    var groupHeaders: [Int: String] { list.headers }
    /// How the rows are arranged: see `ClipPanelBlock`. Derived alongside the headers,
    /// because which rows may share a grid is decided by where the bands break.
    var blocks: [ClipPanelBlock] { list.blocks }

    /// Which face the panel is wearing, and the palette that follows from it. Written by
    /// the controller on every `show()` — the system setting can move while the panel is
    /// away — and by the ☾/☀ button, which is the one thing that changes it while it is up.
    @Published private(set) var theme: ClipPanelTheme = .darkTheme
    /// Set by the controller so the button knows what to write back to the config.
    var appearancePreference: ClipPanelAppearance = .system
    /// Persists the override. Set by the controller; the model has no business knowing
    /// where settings live.
    var persistAppearance: ((ClipPanelAppearance) -> Void)?

    /// How something transient is said out loud.
    ///
    /// Injectable so the announcements can be tested without VoiceOver running, and so
    /// nothing in the model has to know about `NSAccessibility`.
    var announce: (String) -> Void = { message in
        guard !message.isEmpty else { return }
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    /// A short line at the foot of the list saying what just happened.
    ///
    /// Only ever for the actions that leave the panel up — 连续粘贴 and the batch keys.
    /// Everything that closes the panel is confirmed by `ClipboardHUD` instead, which
    /// outlives the window it was triggered from.
    @Published private(set) var toast: String?
    private var toastWork: DispatchWorkItem?
    /// The shortcut sheet over the list. Opened with `?`, and by the hint bar's own `?`.
    @Published var showingShortcuts = false
    /// The first-run card over the list. Shown once, ever — see `ClipboardOnboarding`.
    @Published private(set) var showingOnboarding = false

    /// The last paste failure that still needs the user's attention. It lives in the
    /// panel rather than in a transient HUD so the explanation and its repair actions
    /// remain reachable by pointer, keyboard and VoiceOver.
    @Published private(set) var pasteIssue: ClipboardPasteIssue?

    /// The row currently being dragged out of the list, or nil.
    ///
    /// Set the instant `.onDrag` hands a provider over, cleared when the button comes back
    /// up. Both of the panel's drop targets read it: the 收藏 reorder needs to know which
    /// row is in flight, and 拖入即存 has to ignore a drag that started here rather than
    /// saving the list's own content back into it.
    @Published private(set) var draggingID: UUID?

    /// Whether the drag currently over the list came out of this panel.
    ///
    /// Worked out once per crossing, in `dropEntered`, rather than on every pointer move:
    /// reading it means asking `DropInfo` for its item providers, which rebuilds them off
    /// the pasteboard each time, and `dropUpdated` is asked at the frame rate. Cleared on
    /// the way out of a target so the next drag is judged on its own.
    private(set) var dragIsOwn = false

    /// Whether a drop actually landed in the list during the current resign exemption —
    /// see `ClipboardPanelController.endDragExemption`, which is the only reader.
    private(set) var dropCompletedDuringExemption = false

    /// How wide the list is, in points. A contact sheet has to know its own height
    /// before the geometry reader inside it has measured anything, and that follows from
    /// the width. Written by the controller from `position(_:)`, which is the only thing
    /// that knows — the panel can be squeezed by a small screen.
    @Published var panelWidth: CGFloat = 400

    /// Whether the screen has room for the preview window beside the list. Written by the
    /// controller from `position(_:)`, because placement is the only thing that knows.
    /// The hint bar and the shortcut sheet stop advertising `→` when it is false — a key
    /// that visibly does nothing is worse than one that was never mentioned.
    @Published var previewAvailable = true

    /// Whether something is being held over the list, for the border that says so.
    @Published private(set) var dropTargeted = false
    private var dropHighlightWork: DispatchWorkItem?
    /// Mirrors the system's "reduce motion" setting, so the view layer can drop its
    /// animations too. Written by the controller on every `show()` rather than read
    /// here: the setting can change while the app is running, and the panel is the one
    /// place that has a natural moment to re-read it.
    @Published var reduceMotion = false

    /// What ↩ does, as the settings have it. Written by the controller on every `show()`
    /// for the same reason `reduceMotion` is: the panel reads the setting fresh each time
    /// it opens, and the hint bar and the shortcut sheet have to say whichever it is.
    @Published var returnPastes = true

    /// The "now" the list's band headers are measured against.
    ///
    /// It used to be republished every thirty seconds, and every republish rebuilt the
    /// whole list: a header pass over every row, a fresh arrangement, an O(n) comparison
    /// and — when anything at all differed — a full invalidation of the panel. The rows
    /// stopped showing times in 1.4.0, so the only thing that reading can change is which
    /// band a row is in, and that changes at midnight, not twice a minute. So it now
    /// moves only when a *boundary* has actually been crossed; see `tickClock`.
    @Published private(set) var clockTick = Date()

    /// The same instant, for the one place that does still show a relative time: the
    /// preview card's footer, which says how long ago the entry being looked at was
    /// copied.
    ///
    /// An object of its own, deliberately. Published on the model it would invalidate
    /// the whole panel — the list, every row in it, the header — twice a minute, to
    /// redraw eleven characters in another window. Only `ClipboardPreviewView` observes
    /// this, so only `ClipboardPreviewView` redraws.
    let previewClock = PanelClock()

    /// Whether VoiceOver is running. Read on the way up, and observed while up.
    ///
    /// The one thing that decides whether a row's age is worth computing: with VoiceOver
    /// off nothing will ever read the spoken label, and computing it for every row of
    /// every published list is a `DateFormatter` per old entry for nobody. See
    /// `RowPresentation.spokenTime`.
    ///
    /// Observed rather than only sampled because VoiceOver is very often switched on
    /// *while* looking at something — ⌘F5 is a toggle on the keyboard — and a list whose
    /// rows had no ages until the panel was next reopened would be the one case this
    /// optimisation must not produce.
    private(set) var voiceOverEnabled = false

    func setVoiceOverEnabled(_ enabled: Bool) {
        guard voiceOverEnabled != enabled else { return }
        voiceOverEnabled = enabled
        // The ages are carried in the published list, so they only exist once it is
        // rebuilt. Nothing else about the list changes, and `publish` compares before it
        // writes, so with VoiceOver off this settles to no invalidation at all.
        rebuildGroupHeaders()
    }

    /// The clock the panel's timer reads. A seam, so the thirty-second tick can be
    /// tested without waiting thirty seconds for it.
    var clockSource: () -> Date = { Date() }

    private var clockTimer: Timer?

    /// Whether the panel is on screen, maintained by the controller. Everything the
    /// model does is in aid of drawing a list, so with nothing drawing it there is
    /// nothing worth recomputing — see the observers in `init`.
    private(set) var isPanelVisible = false
    /// Set when a change arrived with the panel away, and the list it would have
    /// rebuilt is therefore stale. Cleared on the way back in, where `reset()` re-runs
    /// the search from scratch and settles every deferred change at once.
    private var needsRefreshOnShow = false
    /// Set while the list is being built for a panel that is only now appearing. The
    /// window fades and swells in around it, and a screenful of rows sliding in under
    /// that reads as a stutter rather than as an arrival.
    private var suppressResultAnimation = false

    /// Asks the search field to take the keyboard back.
    ///
    /// Focus used to be requested by the header's own `.onAppear`, which runs once per
    /// view — and the panel's window is built once and reused for every appearance, so
    /// on the second and every later opening it had already run. Whether the field had
    /// focus then depended on whatever had taken it last: a paste that handed the
    /// keyboard to another application, a failed paste that brought the window back, a
    /// menu. Reopening the panel and finding that typing did nothing is that. It belongs
    /// to the panel's lifecycle rather than to a view's, so it lives here.
    @Published private(set) var searchFocusTick = 0

    func requestSearchFocus() { searchFocusTick &+= 1 }

    /// Bumped only when the selection moved by keyboard. The pointer moves it too, and
    /// scrolling for that would pull the hovered row out from under the pointer — which
    /// lands a different row there, which hovers, which scrolls again.
    @Published private(set) var scrollTick = 0

    /// Which way the selection last moved: -1 up, 1 down, 0 for a jump that is not a
    /// step at all.
    ///
    /// It decides where the list scrolls the selected row to. Every ↑ and ↓ used to
    /// scroll it to the *centre*, which meant walking a list of twenty visible rows
    /// moved the whole list under the eye on every keystroke, one row at a time, forever
    /// — nothing ever stood still, and the row being read was permanently in motion.
    /// Anchoring in the direction of travel instead lets the list hold still until the
    /// selection reaches its far edge and then follow it. Deliberately not published:
    /// it is read in the same breath as `scrollTick`, which is.
    private(set) var scrollAnchorDirection = 0

    /// Where the pointer was when the panel opened, and whether it has since moved.
    ///
    /// The panel usually opens directly under the pointer, so on the very first frame
    /// some row is already hovered. Letting that row take the selection would mean ↩
    /// pastes whatever the pointer happened to be resting on rather than the newest
    /// entry, so hovering only starts steering once the pointer has actually moved.
    private var openPointer = NSEvent.mouseLocation
    private var hoverArmed = false

    /// Where the pointer is, as this model has to read it.
    ///
    /// Injectable so hover can be driven in tests: the "has the pointer really moved since
    /// the panel opened" check would otherwise depend on wherever the real mouse happened
    /// to be. Production always reads the actual mouse.
    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }

    /// The row the pointer is on right now, so `hoverEnded` can tell a move *between* rows
    /// from a move off the list entirely. It cannot be read from `previewIndex` any more,
    /// because that deliberately lags the pointer — see `schedulePreviewSettle`.
    private var hoveredRowIndex: Int?

    /// A pending move of the preview onto the row the pointer has settled on.
    private var previewSettle: DispatchWorkItem?

    /// How long the pointer has to stay on a row before the preview card follows it.
    ///
    /// The card used to follow the row under the pointer the instant the pointer crossed
    /// it, which made the card impossible to *reach* whenever it opened on the far side of
    /// the list: crossing the rows between retargeted it before the pointer arrived, so
    /// the entry being travelled to was gone by the time the pointer got there.
    ///
    /// Holding it by the *direction* the pointer was moving was the first answer, and it
    /// was worse than the problem: moving towards a card on one side held for up to a
    /// quarter of a second while moving away from it followed instantly, so the identical
    /// gesture was fast one way and slow the other. Waiting for the pointer to settle is
    /// symmetric — it does not know or care which side the card is on, or which way the
    /// pointer is going — and it costs the same 90ms whichever row is crossed.
    ///
    /// Short enough to read as immediate, long enough that a continuous crossing never
    /// retargets: every row entered restarts it, so the card moves only once the pointer
    /// has actually stopped on something.
    ///
    /// Settable so a test can drive it. Anything on the main thread that is not running
    /// the run loop cannot be interrupted by a timer, so the tests here assert "has not
    /// happened yet" synchronously and poll for "has happened" — this seam only makes
    /// those polls quicker.
    var previewSettleDelay: TimeInterval = 0.09

    /// The row the preview window is showing. Sticky: it survives the pointer crossing
    /// the gap between the two windows, so reaching for the preview does not empty it
    /// on the way.
    @Published private(set) var previewIndex: Int?
    @Published private(set) var pointerOnList = false
    @Published private(set) var pointerInPreview = false

    /// Held open by `→` rather than by the pointer. Hovering is the only way the preview
    /// could be summoned, which meant someone driving the panel from the keyboard alone
    /// never saw it at all; this is the keyboard's own way in, and it follows the
    /// selection instead of the pointer for as long as it lasts.
    @Published private(set) var previewPinned = false

    /// The preview is open while the pointer is on one of the two windows, or for as
    /// long as the keyboard has asked for it. The two coexist: releasing the pin with a
    /// pointer still on the list leaves the ordinary hover preview behind it.
    var previewOpen: Bool { pointerOnList || pointerInPreview || previewPinned }

    var previewRecord: ClipRecord? {
        guard let previewIndex, results.indices.contains(previewIndex) else { return nil }
        return results[previewIndex]
    }

    /// What the current `results` were matched by, for the highlighting in the rows and
    /// the preview. Deliberately the terms the search *ran with*, not the ones in the
    /// field right now, so a debounced result never highlights a half-typed word.
    var highlightTerms: [String] { list.search.terms }

    /// Rows whose only hit is past the end of their preview, mapped to a snippet of the
    /// text around it.
    var contexts: [UUID: String] { list.search.contexts }
    var matchExplanations: [UUID: [ClipSearchMatchExplanation]] { list.search.explanations }

    /// Loading is independent from `results`: until the store/query is ready, the last
    /// complete answer remains visible instead of becoming a misleading empty state.
    @Published private(set) var isSearchLoading = true

    /// The one write, guarded. `@Published` invalidates on assignment whether or not the
    /// value moved, and this is set on every pass through `refresh` — which a tab, a
    /// keystroke and every copy made anywhere on the machine all reach.
    private func setSearchLoading(_ loading: Bool) {
        guard isSearchLoading != loading else { return }
        isSearchLoading = loading
    }
    @Published private(set) var queryIssue: ClipQueryParseError?

    /// The one write to `queryIssue`, so a syntax error cannot appear without being
    /// said. It is drawn in red under the field — which nobody driving the panel by
    /// keyboard and voice will ever look at, and a search that silently stops returning
    /// anything is the worst way to find out a query is malformed.
    private func setQueryIssue(_ issue: ClipQueryParseError?) {
        guard queryIssue != issue else { return }
        let appeared = queryIssue == nil && issue != nil
        queryIssue = issue
        // Only as the error *appears*. Every further keystroke inside a malformed query
        // moves the reported position, which is a different value and would otherwise be
        // a fresh announcement per character — the error is already being said, and
        // saying it again over itself is how a screen reader becomes unusable.
        guard appeared, let issue else { return }
        announce(PanelSearchAccessibility.queryError(issue))
    }

    /// The store owns validation and encrypted persistence; these are its panel-facing
    /// presentation values and an actionable error if a management operation failed.
    @Published private(set) var smartFilters: [SmartFilter] = []
    @Published private(set) var areSmartFiltersReady = false
    @Published private(set) var activeSmartFilterID: UUID?
    @Published private(set) var smartFilterIssue: String?
    @Published private(set) var pendingSmartFilterDeletion: SmartFilter?

    /// Where ↩ will send the paste: the application that was in front when the panel
    /// opened. Written by the controller, which is the only thing that knows — see
    /// `ClipboardPanelController.previousApp`. Nil when there is nothing worth naming,
    /// which is also how the badge is switched off.
    @Published private(set) var targetAppName: String?
    @Published private(set) var targetAppIcon: NSImage?

    /// The manager owns the panel controller, which owns this model. A strong reference
    /// here would close that cycle; `unowned` made standalone/test-hosted SwiftUI views
    /// dereference freed memory after their manager went away. Detached views simply
    /// become inert until they themselves are released.
    private weak var manager: ClipboardManager?
    private let visualPreviewCache: ClipPreviewCache
    private struct VisualStateEntry {
        let identity: ClipPreviewIdentity
        let state: ClipVisualState
        let generation: UInt64
    }
    /// Deliberately *not* published. Thumbnails finish decoding one at a time, on their
    /// own worker's schedule, and a screenful of pictures used to write this twenty-odd
    /// times in a fraction of a second — twenty-odd full invalidations of the panel, each
    /// one relaying out every row and every sheet, to draw pictures that all arrived
    /// within the same few frames. The writes land here; `visualRevision` is bumped once
    /// at the end of the run loop turn that took them.
    private var visualStates: [UUID: VisualStateEntry] = [:]
    /// The preview card's own images, decoded into a larger bucket than the rows'.
    ///
    /// Kept apart from `visualStates` because that dictionary holds one entry per record
    /// and compares identities: a pane-sized decode written there would retire the row's
    /// smaller one, and the row — whose `onAppear` has already run — would be left waiting
    /// for pixels nobody asked for again. `ClipPreviewIdentity` already tells the two
    /// decodes apart by pixel bucket; this is the matching pair of slots at the model.
    private var paneVisualStates: [UUID: VisualStateEntry] = [:]
    private var paneVisualTokens: [UUID: (identity: ClipPreviewIdentity, token: ClipPreviewRequestToken)] = [:]
    /// Bumped once per turn in which any thumbnail state changed. This is what the list
    /// observes; `visualState(for:)` is what it then reads.
    @Published private(set) var visualRevision: UInt64 = 0
    private var visualCommitScheduled = false
    private var visibleVisualTokens: [UUID: ClipPreviewRequestToken] = [:]
    private var prefetchedVisualTokens: [UUID: ClipPreviewRequestToken] = [:]
    private(set) var visibleVisualIDs = Set<UUID>()
    private var observers: [NSObjectProtocol] = []
    private var voiceOverObservation: NSKeyValueObservation?
    private let searchExecutor: ClipboardPanelSearchExecutor
    private var pendingSearch: DispatchWorkItem?
    private var activeSearch: ClipSearchCancellationToken?
    private var waitingForStoreLoad = false
    private var waitingForSmartFilterLoad = false
    /// Discards the answer to a query that is no longer the current one; results can
    /// come back out of order once the scan is asynchronous.
    private var searchToken: UInt64 = 0

    /// What a cached search answer is an answer *to*. The tab is deliberately not part of
    /// it: the search runs without the tab's narrowing — see `refresh`.
    private struct SearchKey: Equatable {
        var query: String
        var generation: UInt64
        var queriedQueue: Set<UUID>?
    }

    /// The last search outcome, so a change that cannot have changed it — a tab switch,
    /// above all — does not re-run it. One entry: the query and the history move forward,
    /// and an older answer is an answer to a question nobody is asking again.
    private var cachedOutcome: (key: SearchKey, outcome: ClipSearchOutcome)?

    init(
        manager: ClipboardManager, previewCache: ClipPreviewCache? = nil,
        searchExecutor: ClipboardPanelSearchExecutor? = nil
    ) {
        self.manager = manager
        self.visualPreviewCache = previewCache
            ?? ClipPreviewCache(loader: ClipPreviewCache.loader(store: manager.store))
        self.searchExecutor = searchExecutor ?? { [weak store = manager.store] query, queued, reply in
            store?.searchAsync(query, queuedIDs: queued, completion: reply)
        }
        self.visualPreviewCache.setEvictionHandler { [weak self] retained, generation in
            guard let self else { return }
            for (id, token) in Array(self.visibleVisualTokens) where token.generation < generation {
                self.visibleVisualTokens.removeValue(forKey: id)?.cancel()
            }
            for (id, token) in Array(self.prefetchedVisualTokens) where token.generation < generation {
                self.prefetchedVisualTokens.removeValue(forKey: id)?.cancel()
            }
            for (id, entry) in Array(self.paneVisualTokens) where entry.token.generation < generation {
                self.paneVisualTokens.removeValue(forKey: id)?.token.cancel()
            }

            func shouldKeep(_ entry: VisualStateEntry) -> Bool {
                if entry.generation >= generation { return true }
                guard let retained, retained.contains(entry.identity) else { return false }
                if case .loading = entry.state { return false }
                return true
            }

            let beforeVisual = self.visualStates.count
            let beforePaneIDs = Set(self.paneVisualStates.keys)
            self.visualStates = self.visualStates.filter { shouldKeep($0.value) }
            self.paneVisualStates = self.paneVisualStates.filter { shouldKeep($0.value) }
            let evictedPaneIDs = beforePaneIDs.subtracting(self.paneVisualStates.keys)
            let changed = self.visualStates.count != beforeVisual || !evictedPaneIDs.isEmpty

            if self.isPanelVisible {
                if changed {
                    self.scheduleVisualCommit()
                }
                self.resumeVisualRequestsForVisibleRows()
                if let record = self.previewRecord,
                   record.kind == .image, !record.oversized,
                   self.paneVisualStates[record.id] == nil,
                   self.previewOpen || evictedPaneIDs.contains(record.id) {
                    self.paneVisualDidAppear(record, highDetail: false)
                }
            }
        }
        syncQueueState()
        // KVO rather than a notification: `NSWorkspace` publishes VoiceOver's state as an
        // observable property and posts nothing when it changes. ⌘F5 is a key on the
        // keyboard, so it very often changes while the panel is up.
        voiceOverObservation = NSWorkspace.shared.observe(
            \.isVoiceOverEnabled, options: [.initial, .new]
        ) { [weak self] workspace, _ in
            let enabled = workspace.isVoiceOverEnabled
            // KVO callbacks are delivered on whichever thread wrote the property.
            if Thread.isMainThread {
                self?.setVoiceOverEnabled(enabled)
            } else {
                DispatchQueue.main.async { self?.setVoiceOverEnabled(enabled) }
            }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: ClipboardManager.historyChanged, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            // Every system-wide copy posts this, panel or no panel — and a rebuild is a
            // snapshot of the whole history, a search over it and half a dozen published
            // writes. With nothing on screen to show the result to, the work is recorded
            // as owed instead and `panelWillShow()` settles it in one pass.
            guard self.isPanelVisible else {
                self.needsRefreshOnShow = true
                return
            }
            self.refresh(resettingSelection: false)
        })
        observers.append(center.addObserver(
            forName: ClipboardManager.queueChanged, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            // The count and the membership set are cheap and are read from outside the
            // list too (the badge, the row's own marker), so they stay current either way.
            self.syncQueueState()
            guard self.isPanelVisible else {
                self.needsRefreshOnShow = true
                return
            }
            // On the queue tab the queue *is* the list. A queue predicate also consumes
            // real membership from the query snapshot, so both must refresh here.
            if self.filter == .queue || self.queryUsesQueue {
                self.refresh(resettingSelection: false)
            }
        })
        setSearchLoading(!manager.store.isLoaded)
        areSmartFiltersReady = manager.store.areSmartFiltersLoaded
        if manager.store.isLoaded { reloadSmartFilters() } else { waitForStoreLoad() }
        waitForSmartFiltersLoad()
    }

    deinit {
        pendingSearch?.cancel()
        activeSearch?.cancel()
        dropHighlightWork?.cancel()
        visibleVisualTokens.removeAll()
        prefetchedVisualTokens.removeAll()
        paneVisualTokens.removeAll()
        clockTimer?.invalidate()
        voiceOverObservation?.invalidate()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    // MARK: - Dragging and dropping

    func beginRowDrag(_ id: UUID) {
        guard draggingID != id else { return }
        draggingID = id
    }

    func endRowDrag() {
        guard draggingID != nil else { return }
        draggingID = nil
    }

    /// Whether the 收藏 band can be rearranged by dragging right now.
    ///
    /// Only on the 收藏 tab with nothing typed, because only there is the list *exactly*
    /// the band in its stored order — so a row's place on screen is its place in the band
    /// and the reorder needs no translation. Under a query the list is a subset in
    /// relevance order, and dropping a row onto another would be rearranging something the
    /// list is not showing.
    var canReorderPinned: Bool { filter == .pinned && query.isEmpty }

    /// Where the row being dragged currently sits in the list.
    var draggingIndex: Int? {
        guard let draggingID else { return nil }
        return list.indexByID[draggingID]
    }

    /// What `dropEntered` worked out about the drag now over the list.
    func noteDragIsOwn(_ own: Bool) {
        dragIsOwn = own
    }

    /// Invoked immediately when a drop lands during an incoming resign exemption so
    /// `ClipboardPanelController` can resolve without polling.
    var onDropCompleted: (() -> Void)?

    /// A drop was taken. Only read by the exemption that a resign started — see
    /// `ClipboardPanelController.endDragExemption`.
    func noteDropCompleted() {
        dropCompletedDuringExemption = true
        onDropCompleted?()
    }

    func clearDropCompleted() {
        dropCompletedDuringExemption = false
    }

    /// Guarded, because the list *and every row in it* is a drop target: dragging a file
    /// from the top of the panel to the bottom crosses twenty of them, and each crossing
    /// used to assign `true` to a flag that was already true — twenty full invalidations
    /// of the panel during the one gesture that most needs to stay smooth.
    func dropTargetEntered() {
        dropHighlightWork?.cancel()
        dropHighlightWork = nil
        guard !dropTargeted else { return }
        dropTargeted = true
    }

    /// Deferred, like the preview's own hide and for the same shape of reason: the list
    /// and each of its rows is a drop target, so crossing from one row to the next sends
    /// an exit before the next entry and the border would strobe all the way down the
    /// list. A beat's grace turns that back into one steady frame.
    func dropTargetExited() {
        // Recomputed on the way back in. Left set, a foreign drag arriving after one of
        // our own rows had passed through would be refused as "ours" by the first
        // `validateDrop`, which runs before `dropEntered` gets to correct it.
        dragIsOwn = false
        dropHighlightWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.dropHighlightWork = nil
            self?.dropTargeted = false
        }
        dropHighlightWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    /// The drag is over, one way or the other.
    func dropTargetFinished() {
        dragIsOwn = false
        dropHighlightWork?.cancel()
        dropHighlightWork = nil
        guard dropTargeted else { return }
        dropTargeted = false
    }

    /// Any key or click takes the first-run card away. Reports whether there was one to
    /// take, because the key that dismissed it goes on to do its ordinary job.
    @discardableResult
    func dismissOnboarding() -> Bool {
        guard showingOnboarding else { return false }
        showingOnboarding = false
        return true
    }

    /// The queue, as the panel reads it: how many, and which ones.
    /// Every write guarded: this runs on the way through `apply`, which the pointer and
    /// every copy made anywhere on the machine reach, and a set assigned to the same set
    /// it already held is still a full invalidation of the panel.
    private func syncQueueState() {
        guard let manager else {
            if queueCount != 0 { queueCount = 0 }
            if !queuedIDs.isEmpty { queuedIDs = [] }
            return
        }
        let count = manager.queue.count
        if queueCount != count { queueCount = count }
        let ids = Set(manager.queue.ids)
        if queuedIDs != ids { queuedIDs = ids }
    }

    /// Runs only while the panel is on screen — there is nothing to keep fresh once it
    /// is gone, and `reset()` re-reads the clock on the way back in anyway.
    func startClock() {
        stopClock()
        let now = clockSource()
        if clockTick != now { clockTick = now }
        previewClock.advance(to: now)
        // Scheduled in `.common` rather than through `scheduledTimer`: a menu or a
        // scroll puts the run loop into a tracking mode, and a default-mode timer would
        // simply stop ticking for as long as that lasted.
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            self?.tickClock()
        }
        timer.tolerance = 5.0
        RunLoop.main.add(timer, forMode: .common)
        clockTimer = timer
    }

    /// One tick of the panel's clock.
    ///
    /// The preview card is told unconditionally — it is the only thing left that shows a
    /// relative time, and telling it costs one small object's worth of invalidation. The
    /// *list* is told only when the reading it depends on has actually changed: which
    /// band a row falls in, and — while VoiceOver is running — how old each row is said
    /// to be. A tick at 10:00:30 on a Tuesday changes neither, and the list it would have
    /// rebuilt is the list already on screen.
    func tickClock() {
        let now = clockSource()
        previewClock.advance(to: now)
        guard Self.groupingBoundaryCrossed(from: clockTick, to: now) || voiceOverEnabled
        else { return }
        clockTick = now
        rebuildGroupHeaders()
    }

    /// Whether 今天 / 昨天 / 本周 mean different things at these two instants.
    ///
    /// Pure arithmetic over the three dates the bands are decided by — see
    /// `ClipGroupBounds` — rather than a rebuild of the headers to see whether they came
    /// out different. Midnight moves all three; a Monday moves the week as well.
    static func groupingBoundaryCrossed(from: Date, to: Date) -> Bool {
        let before = ClipGroupBounds(now: from)
        let after = ClipGroupBounds(now: to)
        return before.todayStart != after.todayStart
            || before.yesterdayStart != after.yesterdayStart
            || before.weekStart != after.weekStart
    }

    func stopClock() {
        clockTimer?.invalidate()
        clockTimer = nil
    }

    var selected: ClipRecord? {
        results.indices.contains(selectedIndex) ? results[selectedIndex] : nil
    }

    /// The rows an action applies to: the ticked ones if there are any, otherwise
    /// just the highlighted row.
    var actionTargets: [ClipRecord] {
        guard !checked.isEmpty else { return selected.map { [$0] } ?? [] }
        // Ordered as displayed, not as ticked, so a merge comes out in list order.
        return results.filter { checked.contains($0.id) }
    }

    /// How long a keystroke waits to see whether another is right behind it.
    ///
    /// It was 0.12s, from when a search was a scan on the main thread and one per
    /// keystroke was a stutter per keystroke. The search has since moved to a worker and
    /// become cancellable — a newer query retires the one before it mid-walk — so the
    /// wait no longer protects anything; it was simply a tenth of a second added to
    /// every answer. What is left is long enough to fold a burst into one search: two
    /// keys rolled together, an input method committing a phrase, a paste.
    static let searchDebounce: TimeInterval = 0.04

    /// Typing a word should not run one full-text scan per keystroke. Clearing the
    /// field skips the wait — an empty query is a plain array walk, and anything but an
    /// instant return there reads as the panel having got stuck.
    private func scheduleSearch() {
        setSearchLoading(true)
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
            refresh(resettingSelection: true)
            return
        }
        let item = DispatchWorkItem { [weak self] in self?.refresh(resettingSelection: true) }
        pendingSearch = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.searchDebounce, execute: item)
    }

    func refresh(resettingSelection: Bool) {
        guard let manager else { return }
        guard manager.store.isLoaded else {
            setSearchLoading(true)
            needsRefreshOnShow = true
            waitForStoreLoad()
            return
        }
        reloadSmartFilters()
        // Deliberately *without* the tab's own narrowing. Every pill wears the number of
        // rows it would show under the query in the field, and one search that answers
        // for all seven costs far less than seven that each answer for one: the text scan
        // is the expensive half and is exactly the half they would repeat. Cutting the
        // open tab out of that answer is a pass over an array — see `narrowed(_:)`.
        let parsed: ClipQuery
        do {
            parsed = try ClipQueryParser.parse(query)
            setQueryIssue(nil)
        } catch let issue as ClipQueryParseError {
            setQueryIssue(issue)
            setSearchLoading(false)
            return
        } catch {
            setQueryIssue(ClipQueryParseError(position: 0, message: error.localizedDescription))
            setSearchLoading(false)
            return
        }
        // The search is a pure function of the terms and the history, and the store bumps
        // its generation on every change to the latter — so switching tabs, which changes
        // neither, can reuse the last answer instead of scanning the whole history again
        // for a result it already has. Only `narrowed` and the counts are redone, which is
        // one pass over an array. Tab is the hot case: Tab-Tab-Tab through seven pills
        // with a query in the field was seven full-text scans.
        let key = SearchKey(
            query: query, generation: manager.store.generation,
            queriedQueue: parsed.queued == nil ? nil : queuedIDs
        )
        searchToken &+= 1
        let token = searchToken

        if let cached = cachedOutcome, cached.key == key {
            setSearchLoading(false)
            apply(cached.outcome, resettingSelection: resettingSelection)
            return
        }

        // No text and no predicates is only a copy-on-write snapshot plus a stable
        // array walk. Keeping that path synchronous preserves instant panel opening;
        // every meaningful query goes through the cancellable indexed worker below.
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let outcome = ClipSearch.run(
                ClipSearchRequest(query: parsed),
                in: manager.store.searchSnapshot(queuedIDs: queuedIDs)
            )
            cachedOutcome = (key, outcome)
            setSearchLoading(false)
            apply(outcome, resettingSelection: resettingSelection)
            return
        }

        activeSearch?.cancel()
        setSearchLoading(true)
        activeSearch = searchExecutor(query, queuedIDs) { [weak self] result in
            let receive = {
                guard let self, self.searchToken == token else { return }
                self.activeSearch = nil
                self.setSearchLoading(false)
                switch result {
                case .success(let outcome):
                    guard !outcome.cancelled else { return }
                    self.setQueryIssue(nil)
                    self.cachedOutcome = (key, outcome)
                    self.apply(outcome, resettingSelection: resettingSelection)
                case .failure(let issue):
                    // An invalid edit is a field error, not a query with zero matches.
                    self.setQueryIssue(issue)
                }
            }
            if Thread.isMainThread { receive() }
            else { DispatchQueue.main.async(execute: receive) }
        }
    }

    private var queryUsesQueue: Bool {
        (try? ClipQueryParser.parse(query))?.queued != nil
    }

    private func waitForStoreLoad() {
        guard !waitingForStoreLoad, let store = manager?.store else { return }
        waitingForStoreLoad = true
        store.whenLoaded { [weak self] in
            guard let self else { return }
            self.waitingForStoreLoad = false
            self.refresh(resettingSelection: self.results.isEmpty)
            self.waitForSmartFiltersLoad()
        }
    }

    private func waitForSmartFiltersLoad() {
        guard !waitingForSmartFilterLoad, let store = manager?.store else { return }
        waitingForSmartFilterLoad = true
        store.whenSmartFiltersLoaded { [weak self] in
            guard let self else { return }
            self.waitingForSmartFilterLoad = false
            if !self.areSmartFiltersReady { self.areSmartFiltersReady = true }
            self.reloadSmartFilters()
        }
    }

    func reloadSmartFilters() {
        guard let store = manager?.store else { return }
        // An empty value during sidecar loading is not an empty library. Wait for the
        // store's deterministic completion signal before publishing it to an open panel.
        guard store.areSmartFiltersLoaded else {
            if areSmartFiltersReady { areSmartFiltersReady = false }
            waitForSmartFiltersLoad()
            return
        }
        if !areSmartFiltersReady { areSmartFiltersReady = true }
        let latest = store.smartFilters.filters
        if smartFilters != latest { smartFilters = latest }
        if let activeSmartFilterID, !latest.contains(where: { $0.id == activeSmartFilterID }) {
            self.activeSmartFilterID = nil
        }
    }

    var activeSmartFilterName: String? {
        guard let activeSmartFilterID else { return nil }
        return smartFilters.first(where: { $0.id == activeSmartFilterID })?.name
    }

    /// Romanised and edit-distance matches have no literal range to paint in the row.
    /// Surface that evidence explicitly instead of presenting an apparently unrelated
    /// result. Literal/source matches keep using the existing highlight/context paths.
    func visibleMatchExplanation(for recordID: UUID) -> String? {
        let notes = (matchExplanations[recordID] ?? []).compactMap { explanation -> String? in
            let evidence = explanation.matchedText?.trimmingCharacters(in: .whitespacesAndNewlines)
            switch explanation.kind {
            case .pinyin:
                return Self.matchNote(
                    prefix: "拼音匹配", term: explanation.term, evidence: evidence, separator: "→"
                )
            case .initials:
                return Self.matchNote(
                    prefix: "拼音首字母匹配", term: explanation.term,
                    evidence: evidence, separator: "→"
                )
            case .fuzzy:
                return Self.matchNote(
                    prefix: "模糊匹配", term: explanation.term, evidence: evidence, separator: "≈"
                )
            case .exact, .prefix, .substring, .phrase, .source:
                return nil
            }
        }
        guard !notes.isEmpty else { return nil }
        return notes.joined(separator: " · ")
    }

    private static func matchNote(
        prefix: String, term: String, evidence: String?, separator: String
    ) -> String {
        guard let evidence, !evidence.isEmpty,
              evidence.caseInsensitiveCompare(term) != .orderedSame else {
            return "\(prefix)：\(term)"
        }
        return "\(prefix)：\(term) \(separator) \(evidence)"
    }

    @discardableResult
    func saveCurrentSmartFilter(named name: String) -> Bool {
        guard let store = manager?.store else { return false }
        guard store.areSmartFiltersLoaded else {
            smartFilterIssue = "已保存筛选仍在加载，请稍后再试"
            return false
        }
        do {
            _ = try ClipQueryParser.parse(query)
            let saved = try store.saveSmartFilter(name: name, query: query)
            reloadSmartFilters()
            activeSmartFilterID = saved.id
            smartFilterIssue = nil
            return true
        } catch {
            smartFilterIssue = Self.smartFilterMessage(error)
            return false
        }
    }

    @discardableResult
    func applySmartFilter(_ id: UUID) -> Bool {
        reloadSmartFilters()
        guard let saved = smartFilters.first(where: { $0.id == id }) else {
            smartFilterIssue = "这个已保存筛选已不存在"
            return false
        }
        query = saved.query
        activeSmartFilterID = saved.id
        smartFilterIssue = nil
        return true
    }

    @discardableResult
    func renameSmartFilter(_ id: UUID, to name: String) -> Bool {
        guard let store = manager?.store,
              let existing = smartFilters.first(where: { $0.id == id }) else {
            smartFilterIssue = "这个已保存筛选已不存在"
            return false
        }
        do {
            _ = try store.saveSmartFilter(name: name, query: existing.query, id: id)
            reloadSmartFilters()
            smartFilterIssue = nil
            return true
        } catch {
            smartFilterIssue = Self.smartFilterMessage(error)
            return false
        }
    }

    @discardableResult
    func deleteSmartFilter(_ id: UUID) -> Bool {
        guard let store = manager?.store else { return false }
        do {
            try store.deleteSmartFilter(id)
            reloadSmartFilters()
            if activeSmartFilterID == id { activeSmartFilterID = nil }
            smartFilterIssue = nil
            return true
        } catch {
            smartFilterIssue = Self.smartFilterMessage(error)
            return false
        }
    }

    func dismissSmartFilterIssue() { smartFilterIssue = nil }

    func requestSmartFilterDeletion(_ filter: SmartFilter) {
        guard smartFilters.contains(where: { $0.id == filter.id }) else {
            smartFilterIssue = "这个已保存筛选已不存在"
            return
        }
        pendingSmartFilterDeletion = filter
    }

    func cancelSmartFilterDeletion() { pendingSmartFilterDeletion = nil }

    @discardableResult
    func confirmSmartFilterDeletion() -> Bool {
        guard let pendingSmartFilterDeletion else { return false }
        self.pendingSmartFilterDeletion = nil
        return deleteSmartFilter(pendingSmartFilterDeletion.id)
    }

    /// The panel's local key monitor runs before AppKit buttons see Return/Escape. Route
    /// those two keys to the visible native confirmation so keyboard users get exactly
    /// the same destructive boundary as pointer and VoiceOver users.
    @discardableResult
    func handleSmartFilterDeletionKey(_ keyCode: UInt16) -> Bool {
        guard pendingSmartFilterDeletion != nil else { return false }
        switch keyCode {
        case 36, 76:
            _ = confirmSmartFilterDeletion()
            return true
        case 53:
            cancelSmartFilterDeletion()
            return true
        default:
            return false
        }
    }

    private static func smartFilterMessage(_ error: Error) -> String {
        switch error {
        case SmartFilterStore.Failure.invalidName:
            return "名称不能为空，且不能超过 80 个字符"
        case SmartFilterStore.Failure.duplicateName:
            return "已有同名筛选，请换一个名称"
        case SmartFilterStore.Failure.invalidQuery(let message):
            return "查询无效：\(message)"
        default:
            return "无法保存筛选：\(error.localizedDescription)"
        }
    }

    static let querySuggestionCatalog: [PanelQuerySuggestion] = [
        PanelQuerySuggestion(token: #"app:"Safari""#, title: "来源应用", detail: "限定复制内容的应用"),
        PanelQuerySuggestion(token: "type:image", title: "内容类型", detail: "text、url、image、files 等"),
        PanelQuerySuggestion(token: "is:pinned", title: "收藏状态", detail: "加 - 可排除收藏"),
        PanelQuerySuggestion(token: "is:queued", title: "粘贴队列", detail: "只看当前真实队列成员"),
        PanelQuerySuggestion(token: "after:2026-01-01", title: "日期范围", detail: "也可使用 before:YYYY-MM-DD"),
        PanelQuerySuggestion(token: #""完整短语" -草稿"#, title: "短语与排除", detail: "引号精确匹配，- 排除条件"),
    ]

    /// The last answer, kept because the question is asked far more often than it
    /// changes: the header is rebuilt on every change the panel publishes, and this is
    /// a split of the query, six lowercasings and twelve substring searches — all to
    /// produce, nearly always, the same six-element array as last time. Keyed by the
    /// fragment rather than the query, so typing inside a word that matches nothing new
    /// does not recompute either.
    private var suggestionMemo: (fragment: String, value: [PanelQuerySuggestion])?

    var querySuggestions: [PanelQuerySuggestion] {
        let fragment = query.split(whereSeparator: \Character.isWhitespace).last
            .map(String.init)?.lowercased() ?? ""
        if let memo = suggestionMemo, memo.fragment == fragment { return memo.value }
        let value: [PanelQuerySuggestion]
        if fragment.isEmpty {
            value = Self.querySuggestionCatalog
        } else {
            let matches = Self.querySuggestionCatalog.filter {
                $0.token.lowercased().contains(fragment)
                    || $0.title.lowercased().contains(fragment)
            }
            value = matches.isEmpty ? Self.querySuggestionCatalog : matches
        }
        suggestionMemo = (fragment, value)
        return value
    }

    func insertQuerySuggestion(_ suggestion: PanelQuerySuggestion) {
        if query.isEmpty || query.last?.isWhitespace == true {
            query += suggestion.token
        } else if let boundary = query.lastIndex(where: \Character.isWhitespace) {
            query.replaceSubrange(query.index(after: boundary)..., with: suggestion.token)
        } else {
            query = suggestion.token
        }
    }

    /// Reduces a search outcome to the queued entries, in dispensing order.
    ///
    /// Done here rather than in `ClipSearch` because the queue is not a property of a
    /// record: the search stays a pure function of the history, and the tab that reads
    /// it differently does the reordering itself. With a query in the field this is the
    /// intersection of the two, which keeps searching inside the queue working exactly
    /// as it does everywhere else.
    private func queueOrdered(_ records: [ClipRecord]) -> [ClipRecord] {
        guard let manager else { return [] }
        var byID: [UUID: ClipRecord] = [:]
        for record in records { byID[record.id] = record }
        return manager.queue.ids.compactMap { byID[$0] }
    }

    /// The open tab's own cut of a search that ran without it.
    private func narrowed(_ records: [ClipRecord]) -> [ClipRecord] {
        switch filter {
        case .all: return records
        case .pinned: return records.filter(\.pinned)
        case .queue: return queueOrdered(records)
        case .text, .url, .image, .files:
            guard let kind = filter.kind else { return records }
            return records.filter { $0.kind == kind }
        }
    }

    /// One walk over the matches for all seven pills. `.all` is the whole set by
    /// definition, and the queue counts what it has in common with it — the queue tab is
    /// an intersection, so its pill has to be one too or the number would promise rows
    /// the tab does not show.
    private static func filterCounts(
        in records: [ClipRecord], queued: Set<UUID>
    ) -> [PanelFilter: Int] {
        var pinned = 0
        var inQueue = 0
        var byKind: [ClipKind: Int] = [:]
        for record in records {
            if record.pinned { pinned += 1 }
            if queued.contains(record.id) { inQueue += 1 }
            byKind[record.kind, default: 0] += 1
        }
        var counts: [PanelFilter: Int] = [.all: records.count, .pinned: pinned, .queue: inQueue]
        for filter in PanelFilter.allCases {
            guard let kind = filter.kind else { continue }
            counts[filter] = byKind[kind] ?? 0
        }
        return counts
    }

    /// Internal rather than private so its publish budget can be asserted directly: what
    /// one search answer costs the panel is a property worth pinning, and measuring it
    /// through the debounce and the executor would be measuring those as well.
    func apply(_ outcome: ClipSearchOutcome, resettingSelection: Bool) {
        // Ahead of the counts, one of which is read off the queue's membership.
        syncQueueState()
        let rows = narrowed(outcome.records)
        let search = SearchPresentation(
            terms: outcome.terms,
            contexts: outcome.contexts,
            explanations: outcome.matchExplanations,
            counts: Self.filterCounts(in: outcome.records, queued: queuedIDs)
        )
        // Rows arriving and leaving are worth a transition; a list built for a panel that
        // is not on screen, or one drawn under "reduce motion", is not. Nor is the first
        // list of an appearance — see `panelWillShow()`.
        // Rows arriving one at a time are worth a transition; a list *replaced* is not.
        // Switching tab or typing a query swaps every row at once, and sliding twenty
        // rows out from under three that are sliding in is the smear the panel was
        // showing on every ⇥. `resettingSelection` is exactly "this is a different list".
        let motion = isPanelVisible && !reduceMotion && !suppressResultAnimation
            && !resettingSelection
        // One published write for the rows, their bands, their arrangement, what they
        // were matched by and what every pill says — all of which this one answer
        // decides. Everything below is guarded, so an answer that changed none of them
        // costs nothing at all.
        //
        // Not wrapped in `withAnimation(nil)` when there is nothing to animate, and the
        // difference is not cosmetic. A write made under an explicit transaction cannot
        // be batched with the writes around it, so SwiftUI renders whatever is pending
        // *before* it and then renders it again at the first write *after* it — both
        // synchronously, inside this function. Opening the panel was the list laid out
        // three times before the window was on screen, and every search answer and every
        // ⇥ was two. Left in the default transaction, all of an answer's writes are one
        // pass, made when the run loop next turns.
        if motion {
            withAnimation(.easeOut(duration: 0.15)) { publish(rows, search: search) }
        } else {
            publish(rows, search: search)
        }
        if !checked.isEmpty {
            let survivors = checked.filter { list.indexByID[$0] != nil }
            if survivors != checked { checked = survivors }
        }
        if resettingSelection {
            if selectedIndex != 0 { selectedIndex = 0 }
            // A different list entirely; the top of it is not "one row up".
            scrollAnchorDirection = 0
            scrollTick &+= 1
        } else {
            let clamped = min(selectedIndex, max(0, rows.count - 1))
            if clamped != selectedIndex { selectedIndex = clamped }
        }
        syncPinnedPreview()
        updateVisualPrefetch(around: selectedIndex)
    }

    /// Bands are drawn from the results and the clock, so they are rebuilt wherever
    /// either moves — after a search, and whenever the clock crosses a band boundary.
    ///
    /// Suppressed while a search is on: results come back in relevance order, where a
    /// date boundary is noise rather than structure. Read from the terms the *results*
    /// were matched by rather than from the field, so a header does not flicker away
    /// during the debounce and back again when the answer disagrees. Suppressed on the
    /// queue tab for a different reason — the order there is the paste order, and "今天"
    /// cutting through it would suggest a grouping the list does not have.
    private func rebuildGroupHeaders() {
        publish(results, search: list.search)
    }

    /// Works out the bands, the arrangement and precomputed indices for these rows,
    /// and publishes all of it together. The single place any of it changes.
    ///
    /// The queue tab keeps pictures as rows rather than folding them into a contact
    /// sheet: the order there is the dispensing order, and a sheet reads as a set rather
    /// than as a sequence.
    private func publish(_ rows: [ClipRecord], search: SearchPresentation) {
        var next = PanelList(records: rows)
        next.search = search
        next.headers = Self.headers(for: rows, terms: search.terms, filter: filter, now: clockTick)
        next.blocks = ClipPanelLayout.blocks(
            results: rows, headers: next.headers, collapseImages: filter != .queue
        )
        next.spokenTimeTick = voiceOverEnabled ? clockTick : nil

        var indexByID: [UUID: Int] = [:]
        indexByID.reserveCapacity(rows.count)
        for (index, record) in rows.enumerated() {
            indexByID[record.id] = index
        }
        next.indexByID = indexByID

        var laidOut: [LaidOutBlock] = []
        laidOut.reserveCapacity(next.blocks.count)
        var gridRecordIDs: Set<UUID> = []
        for block in next.blocks {
            guard rows.indices.contains(block.start) else { continue }
            switch block {
            case .row(let index):
                if index < rows.count {
                    laidOut.append(LaidOutBlock(block: block, id: rows[index].id))
                }
            case .grid(let range):
                let end = min(range.upperBound, rows.count)
                guard end > range.lowerBound else { continue }
                let clamped: ClipPanelBlock = end == range.upperBound
                    ? block : .grid(range.lowerBound..<end)
                laidOut.append(LaidOutBlock(block: clamped, id: rows[range.lowerBound].id))
                for index in range.lowerBound..<end {
                    gridRecordIDs.insert(rows[index].id)
                }
            }
        }
        next.laidOut = laidOut
        next.gridRecordIDs = gridRecordIDs

        guard next != list else { return }
        list = next
        // The ordinals are a fact about the list as much as about the ticks: a row
        // deleted out from under a batch renumbers everything after it.
        if !checked.isEmpty { rebuildCheckedOrdinals() }
    }

    /// Suppressed while a search is on: results come back in relevance order, where a
    /// date boundary is noise rather than structure. Read from the terms the *results*
    /// were matched by rather than from the field, so a header does not flicker away
    /// during the debounce and back again when the answer disagrees. Suppressed on the
    /// queue tab for a different reason — the order there is the paste order, and "今天"
    /// cutting through it would suggest a grouping the list does not have.
    private static func headers(
        for rows: [ClipRecord], terms: [String], filter: PanelFilter, now: Date
    ) -> [Int: String] {
        guard terms.isEmpty, filter != .queue, !rows.isEmpty else { return [:] }
        let bounds = ClipGroupBounds(now: now)
        var headers: [Int: String] = [:]
        var previous: ClipGroup?
        for (index, record) in rows.enumerated() {
            let group = bounds.group(of: record)
            if group != previous { headers[index] = group.title }
            previous = group
        }
        return headers
    }

    func reset() {
        pendingSearch?.cancel()
        pendingSearch = nil
        activeSearch?.cancel()
        activeSearch = nil
        searchToken &+= 1
        if !query.isEmpty {
            suppressQueryDidSet = true
            query = ""
            suppressQueryDidSet = false
        }
        if activeSmartFilterID != nil { activeSmartFilterID = nil }
        setQueryIssue(nil)
        // The tab survives the panel going away, because which kind of thing you are
        // looking for rarely changes between two openings — and reopening onto 全部 every
        // time made the pills something to re-set rather than something to set. The query
        // and the multi-selection do not survive: those are one errand each.
        //
        // What it does not survive is having nothing left in it; that is settled below,
        // once the list has been rebuilt and there is an answer to look at.
        syncQueueState()
        if !checked.isEmpty { checked = [] }
        clearToast()
        if showingShortcuts { showingShortcuts = false }
        if showingOnboarding { showingOnboarding = false }
        if pasteIssue != nil { pasteIssue = nil }
        endRowDrag()
        dropTargetFinished()
        clearDropCompleted()
        if selectedIndex != 0 { selectedIndex = 0 }
        openPointer = pointerLocation()
        hoverArmed = false
        if previewIndex != nil { previewIndex = nil }
        if previewPinned { previewPinned = false }
        if pointerOnList { pointerOnList = false }
        if pointerInPreview { pointerInPreview = false }
        cancelPreviewSettle()
        hoveredRowIndex = nil
        // Read fresh on the way in: an appearance may be hours after the last one, and
        // the bands the list about to be built is divided into are decided from this.
        let now = clockSource()
        if clockTick != now { clockTick = now }
        previewClock.advance(to: now)
        refresh(resettingSelection: true)
        // Any page can be emptied while the panel is away: the queue by dispensing its
        // last row, every other one by the retention sweep or by 清空历史. Coming back to
        // an empty page instead of the history reads as the history having been lost, so
        // a remembered tab is only kept while it still has something in it. Decided from
        // `results` rather than from the counts, and safe to read here because the query
        // is empty by now — which is the one case where the search above ran
        // synchronously. Assigning the filter re-runs it.
        if results.isEmpty, filter != .all { filter = .all }
    }

    /// What ↩ will paste into, as the header's badge draws it.
    func setPasteTarget(name: String?, icon: NSImage?) {
        if targetAppName != name { targetAppName = name }
        if targetAppIcon !== icon { targetAppIcon = icon }
    }

    func presentPasteIssue(_ result: ClipboardOperationResult) {
        let next = ClipboardPasteIssue.make(from: result)
        if pasteIssue != next { pasteIssue = next }
    }

    func dismissPasteIssue() {
        if pasteIssue != nil { pasteIssue = nil }
    }

    func noteAccessibilityPermissionGranted() {
        guard pasteIssue?.offersAccessibilitySettings == true else { return }
        pasteIssue = ClipboardPasteIssue(
            title: "辅助功能权限已开启",
            detail: "内容、查询和选择仍在原位。现在可以重新粘贴。",
            offersAccessibilitySettings: false
        )
    }

    /// The panel is on its way up. `reset()` re-runs the search against a fresh
    /// snapshot, so it is also the refresh every change deferred while the panel was
    /// away was waiting for — hence the flag being cleared rather than acted on.
    func panelWillShow() {
        isPanelVisible = true
        needsRefreshOnShow = false
        // Sampled again on the way up as well as observed, because the observation is
        // only as good as the last time it fired: it decides whether every row's age is
        // worth computing, and the first list of an appearance is built below.
        voiceOverEnabled = NSWorkspace.shared.isVoiceOverEnabled
        reloadSmartFilters()
        waitForSmartFiltersLoad()
        // `reset()`'s refresh is synchronous — it runs with an empty query — so this is
        // lifted again by the time anything else can reach the model.
        suppressResultAnimation = true
        reset()
        suppressResultAnimation = false
        // After `reset()`, which clears the layer these two share: the very first
        // appearance should be showing the card and not also the shortcut sheet.
        if ClipboardOnboarding.shouldShow {
            showingOnboarding = true
            ClipboardOnboarding.markShown()
        }
        startClock()
        // Whatever was laid out while the panel was off screen — a prewarm, above all —
        // has not asked for its pictures yet.
        resumeVisualRequestsForVisibleRows()
        // Last, and explicitly: the window is reused between appearances, so nothing in
        // the view layer runs again to ask for this. See `searchFocusTick`.
        requestSearchFocus()
    }

    /// The panel has gone. Nothing is being drawn from here until it comes back.
    func panelDidHide() {
        isPanelVisible = false
        pendingSearch?.cancel()
        pendingSearch = nil
        activeSearch?.cancel()
        activeSearch = nil
        setSearchLoading(false)
        // Clear transient pointer/preview/target/selection state immediately so nothing
        // is retained while hidden and no hidden preview view can observe a stale record.
        cancelPreviewSettle()
        hoveredRowIndex = nil
        if previewIndex != nil { previewIndex = nil }
        if pointerOnList { pointerOnList = false }
        if pointerInPreview { pointerInPreview = false }
        if previewPinned { previewPinned = false }
        if targetAppName != nil { targetAppName = nil }
        if targetAppIcon != nil { targetAppIcon = nil }
        cachedOutcome = nil
        if !checked.isEmpty { checked = [] }
        if !checkedOrdinals.isEmpty { checkedOrdinals = [:] }
        // A drag can outlive the list it started in — the panel closes the moment a row is
        // dropped somewhere else — and neither of these may be left set behind it, or the
        // next appearance would open believing a drag were still in progress.
        endRowDrag()
        dropTargetFinished()
        // `sheetRegistry` and `visibleVisualIDs` are deliberately *not* cleared here.
        // Hiding the panel orders a window out; it does not tear the view tree down, so
        // no row runs `onDisappear` and no sheet re-runs `onAppear` on the way back. A
        // set emptied here would therefore never be refilled, and the second appearance
        // would open with a list that answers no rubber band and shows no thumbnail past
        // the prefetch window. Both are records of what SwiftUI still has laid out, and
        // both are already defended against a list that changed underneath them — see
        // `sheetRegistrations` and the `results` membership test in `resume…`.
        visibleVisualTokens.removeAll()
        prefetchedVisualTokens.removeAll()
        visualStates.removeAll()
        paneVisualTokens.removeAll()
        paneVisualStates.removeAll()
        // Deliberately do NOT call `scheduleVisualCommit()` while hidden: invalidating
        // hidden SwiftUI views wakes AttributeGraph and can mount animating spinners.
        // Model-owned references and `ClipPreviewCache` entries are dropped immediately
        // here; SwiftUI-held bitmaps in the hidden view tree are released on idle
        // teardown or memory pressure (`panelDidUnload()`).
        clearPreviewCache()
        visualPreviewCache.handlePanelClosed()
        stopClock()
    }

    /// Called only when the panel `NSWindow` / `NSHostingView` is actually torn down on
    /// idle timeout or memory pressure while hidden. Unlike `panelDidHide()`, tearing
    /// down the hosting view ensures SwiftUI will re-run `onAppear` for every row and
    /// contact sheet on the next open.
    func panelDidUnload() {
        panelDidHide()
        if list != .empty { list = .empty }
        sheetRegistry.removeAll(keepingCapacity: false)
        visibleVisualIDs.removeAll(keepingCapacity: false)
        visualStates.removeAll(keepingCapacity: false)
        paneVisualStates.removeAll(keepingCapacity: false)
        visibleVisualTokens.removeAll(keepingCapacity: false)
        prefetchedVisualTokens.removeAll(keepingCapacity: false)
        paneVisualTokens.removeAll(keepingCapacity: false)
        presentationCache.removeAll(keepingCapacity: false)
        clearPreviewCache()
        cachedOutcome = nil
        ClipRowTextMetrics.clearCache()
    }

    // MARK: - Appearance

    /// The two accessibility settings the palette answers to, as of the last appearance.
    /// Kept so the ☾/☀ button can re-resolve the face without being told them again.
    private(set) var reduceTransparency = false
    private(set) var increaseContrast = false

    /// Called by the controller on the way up, with whatever the config says and what
    /// the system is doing right now.
    func applyAppearance(
        _ preference: ClipPanelAppearance, systemIsDark: Bool,
        reduceTransparency: Bool = false, increaseContrast: Bool = false
    ) {
        appearancePreference = preference
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
        let next = ClipPanelTheme.resolved(
            dark: preference.forcedDark ?? systemIsDark,
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast
        )
        if theme != next { theme = next }
    }

    /// The ☾/☀ button. Always lands on an explicit value — see `toggled(currentlyDark:)`.
    func toggleAppearance() {
        let next = appearancePreference.toggled(currentlyDark: theme.dark)
        appearancePreference = next
        theme = .resolved(
            dark: next.forcedDark ?? theme.dark,
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast
        )
        persistAppearance?(next)
    }

    // MARK: - Toast

    /// Says what just happened, at the foot of the list, for about a second.
    ///
    /// Replaces rather than queues: two of these in quick succession are one action
    /// repeated, and the second is the one worth reading.
    func flash(_ message: String) {
        toastWork?.cancel()
        toast = message
        // The toast is drawn for the eye and hidden from the accessibility tree — it is
        // a caption on an action that has already happened, and a VoiceOver user who had
        // to *find* it would be finding it after it had gone. Announced instead, which is
        // how a transient status reaches them: spoken where it happens, over whatever
        // they were on, and leaving nothing behind to navigate past.
        announce(message)
        let work = DispatchWorkItem { [weak self] in
            self?.toastWork = nil
            self?.toast = nil
        }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    func clearToast() {
        toastWork?.cancel()
        toastWork = nil
        if toast != nil { toast = nil }
    }

    // MARK: - Selection

    /// Where a ticked row sits in the order the batch will actually be acted on.
    ///
    /// List order, not the order they were ticked in: `actionTargets` merges in list
    /// order, so a badge counting clicks would be promising a sequence the paste does
    /// not honour. Nil for rows that are not ticked.
    func checkedOrdinal(of id: UUID) -> Int? { checkedOrdinals[id] }

    /// List order, not the order they were ticked in — see above.
    private func rebuildCheckedOrdinals() {
        guard !checked.isEmpty else {
            if !checkedOrdinals.isEmpty { checkedOrdinals = [:] }
            return
        }
        var ordinals: [UUID: Int] = [:]
        ordinals.reserveCapacity(checked.count)
        var ordinal = 0
        for record in results where checked.contains(record.id) {
            ordinal += 1
            ordinals[record.id] = ordinal
        }
        checkedOrdinals = ordinals
    }

    /// Where each contact sheet on screen is, and which rows it holds.
    ///
    /// Keyed by the sheet's first row, which is also a block's identity. Deliberately not
    /// published: it is written during layout — every sheet, on every scroll frame — and
    /// it is read at exactly one moment, when a rubber band is being dragged.
    private var sheetRegistry: [Int: ClipSheetRegistration] = [:]

    /// In list order, so a band that crosses a seam resolves in the order a batch is
    /// acted on — and only the sheets the list currently has.
    ///
    /// A registration is a fact about a layout, and the list can be rebuilt underneath
    /// one: a copy made in another application while the panel is open renumbers every
    /// block below it. A stale entry would then be a rectangle on screen mapped to rows
    /// that have moved, so anything that is no longer a block of exactly this shape is
    /// dropped rather than trusted.
    var sheetRegistrations: [ClipSheetRegistration] {
        let live = Set(blocks.filter(\.isGrid).map(\.indices))
        return sheetRegistry.values
            .filter { live.contains($0.range) }
            .sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    func registerSheet(_ registration: ClipSheetRegistration) {
        sheetRegistry[registration.range.lowerBound] = registration
    }

    /// Takes a sheet out only if the entry still describes *that* sheet.
    ///
    /// Two sheets can share a first row. Deleting a picture inside a long run renumbers
    /// the run's second block from, say, `12..<17` to `12..<16`, and if the row at 12 is
    /// itself replaced the list gives the block a new identity: SwiftUI then runs the new
    /// view's `onAppear` *before* the old view's `onDisappear`, and an unregister keyed on
    /// the first row alone would delete the registration that had just arrived — leaving
    /// a visible sheet that answers no rubber band. Matching the range makes the late
    /// disappearance a no-op, which is what it means.
    func unregisterSheet(_ range: Range<Int>) {
        guard sheetRegistry[range.lowerBound]?.range == range else { return }
        sheetRegistry.removeValue(forKey: range.lowerBound)
    }

    /// What a ⌘-drag has swept over, wherever it started and wherever it has reached.
    ///
    /// A long run of pictures is several sheets, each with a marquee view of its own, and
    /// a mouse sequence belongs to whichever view took the press. So the band is resolved
    /// here, in the list's coordinates, against every sheet on screen — otherwise a drag
    /// that began in one sheet selected nothing at all in the next.
    func applyMarquee(_ band: CGRect) {
        let hits = ClipMarqueeResolver.hits(in: band, sheets: sheetRegistrations)
        setChecked(hits.compactMap { results.indices.contains($0) ? results[$0].id : nil })
    }

    /// What a ⌘-drag over a grid leaves behind. Replaces the whole set rather than
    /// merging into it: the marquee is a live rubber band, and rows have to *leave* the
    /// selection as it is dragged back over them.
    func setChecked(_ ids: [UUID]) {
        let next = Set(ids)
        guard next != checked else { return }
        checked = next
    }

    /// ↑ and ↓ inside a contact sheet move a line, not a picture — which is three
    /// pictures — and step out of the grid at its edges the way any other row would.
    /// Everywhere else this is exactly `move(by:extending:)`.
    func moveVertically(_ direction: Int, extending: Bool) {
        guard !results.isEmpty else { return }
        // The *run*, not the block: a long run of pictures is drawn as several sheets so
        // the list can virtualise them, and the keyboard must not be able to tell — see
        // `ClipPanelLayout.gridRun`.
        guard let run = ClipPanelLayout.gridRun(
            containing: selectedIndex, in: blocks, headers: groupHeaders
        ) else {
            move(by: direction, extending: extending)
            return
        }
        let stride = ClipPanelLayout.gridColumns
        let target = selectedIndex + direction * stride
        if run.contains(target) {
            move(by: direction * stride, extending: extending)
        } else if direction > 0 {
            // Off the bottom line of the sheet: the next row after it, wherever the
            // partial last line ended.
            move(by: run.upperBound - selectedIndex, extending: extending)
        } else {
            move(by: run.lowerBound - 1 - selectedIndex, extending: extending)
        }
    }

    /// Whether ← and → are the grid's own, rather than the preview's. Only inside a
    /// contact sheet, where a row is a line and stepping along it is the obvious thing
    /// those keys do.
    func gridContainsSelection() -> Bool {
        ClipPanelLayout.block(containing: selectedIndex, in: blocks)?.isGrid ?? false
    }

    func move(by delta: Int, extending: Bool) {
        guard !results.isEmpty else { return }
        let previous = selectedIndex
        selectedIndex = min(max(0, selectedIndex + delta), results.count - 1)
        scrollAnchorDirection = delta == 0 ? 0 : (delta > 0 ? 1 : -1)
        scrollTick &+= 1
        syncPinnedPreview()
        updateVisualPrefetch(around: selectedIndex)
        guard extending, selectedIndex != previous else { return }
        // A jump of more than one row — a page, or an end — has to tick everything it
        // passed over, or ⇧PgDn would select two rows ten apart and nothing between.
        // Assigned once rather than inserted one at a time: each write to `checked` is a
        // published change and a rebuild of the ordinals.
        var next = checked
        for index in min(previous, selectedIndex)...max(previous, selectedIndex) {
            next.insert(results[index].id)
        }
        if next != checked { checked = next }
    }

    func moveToEdge(_ delta: Int) {
        guard !results.isEmpty else { return }
        selectedIndex = delta < 0 ? 0 : results.count - 1
        // An end is not a step: there is no "just past the edge" to reveal, and the row
        // that was jumped to should land somewhere it can be read.
        scrollAnchorDirection = 0
        scrollTick &+= 1
        syncPinnedPreview()
        updateVisualPrefetch(around: selectedIndex)
    }

    /// A preview held open by the keyboard shows the row the keyboard is on. Called
    /// wherever the selection or the list itself moves; a no-op while the preview is
    /// merely being hovered, which is the pointer's business.
    private func syncPinnedPreview() {
        guard previewPinned else { return }
        let next = results.indices.contains(selectedIndex) ? selectedIndex : nil
        if previewIndex != next { previewIndex = next }
    }

    /// `→`: hold the preview open on the selected row.
    func pinPreview() {
        guard !results.isEmpty else { return }
        if !previewPinned { previewPinned = true }
        if previewIndex != selectedIndex { previewIndex = selectedIndex }
    }

    /// `←`: let it go. The pointer may still be keeping it up, which is intentional.
    func unpinPreview() {
        if previewPinned { previewPinned = false }
    }

    /// The pointer came to rest on a row. Opens the preview on it, and takes the
    /// selection with it — but only once the pointer has really moved since the panel
    /// opened.
    /// Every write here is guarded, because each one that lands is a full SwiftUI
    /// invalidation of the panel *and* a `syncPreview` in the controller. Crossing a row
    /// used to publish three changes whether or not anything had moved; the pointer
    /// walking a list is the busiest thing the panel ever does, and two thirds of that
    /// work was rebuilding a list that was already correct.
    func hover(_ index: Int) {
        guard results.indices.contains(index) else { return }
        hoveredRowIndex = index
        let now = pointerLocation()
        if !pointerOnList { pointerOnList = true }
        // Scheduled before the arming check below, and deliberately: the pointer landing
        // on the row the panel opened under and then moving a couple of points *within*
        // it never produces another `onHover`, so a preview that waited for arming would
        // never open at all.
        schedulePreviewSettle(to: index)

        // The panel opens under the pointer, so the row it lands on is not a choice and
        // must not be highlighted as one until the pointer has actually moved. The
        // scheduled preview above is deliberately exempt — see its comment.
        if !hoverArmed {
            guard abs(now.x - openPointer.x) > 2 || abs(now.y - openPointer.y) > 2 else { return }
            hoverArmed = true
        }
        // The highlight under the pointer moves at once — it has to be there before the
        // eye arrives. Only the card waits for the pointer to settle.
        if selectedIndex != index { selectedIndex = index }
        updateVisualPrefetch(around: index)
    }

    /// Moves the preview onto a row once the pointer has actually stopped there.
    ///
    /// Restarted by every row the pointer enters, so a sweep across the list never
    /// retargets the card — and never reads a payload for a row merely passed over — and
    /// the card moves once, onto the row the pointer came to rest on.
    private func schedulePreviewSettle(to index: Int) {
        previewSettle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.previewSettle = nil
            if self.previewIndex != index { self.previewIndex = index }
        }
        previewSettle = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + previewSettleDelay, execute: work
        )
    }

    /// Drops a pending move. Called when the pointer reaches the card, which is the point
    /// of the whole arrangement: the entry the card is showing is the one being travelled
    /// to, and a move onto some row crossed on the way must not undo that.
    private func cancelPreviewSettle() {
        previewSettle?.cancel()
        previewSettle = nil
    }

    /// The pointer left a row. `previewIndex` deliberately stays put: the controller
    /// closes the preview on a short delay, and the pointer is over neither window
    /// while it crosses the gap towards the preview.
    ///
    /// Guarded on the row the pointer was actually last on rather than on `previewIndex`,
    /// which now lags it: stepping straight from one row onto the next must not read as
    /// leaving the list just because the card has not caught up yet. SwiftUI does not
    /// promise which of the two callbacks runs first, and this has to be right either way.
    func hoverEnded(_ index: Int) {
        guard hoveredRowIndex == index else { return }
        hoveredRowIndex = nil
        guard pointerOnList else { return }
        pointerOnList = false
    }

    func setPointerInPreview(_ inside: Bool) {
        // Reaching the card is the end of the journey the settle delay exists to protect.
        if inside { cancelPreviewSettle() }
        guard pointerInPreview != inside else { return }
        pointerInPreview = inside
    }

    /// Told how tall the preview pane's content actually came out, once it has been laid
    /// out. Set by the controller, which is what sizes the card — see
    /// `ClipboardPanelController.previewHeight(for:width:)`.
    ///
    /// A callback rather than a published value on purpose: the list observes this model,
    /// and a number only the card's *window* cares about is not worth a pass over every
    /// visible row each time the pointer settles somewhere new.
    var previewContentMeasured: ((ClipRecord, CGFloat) -> Void)?

    func reportPreviewContentHeight(_ height: CGFloat, for record: ClipRecord) {
        guard height > 0 else { return }
        previewContentMeasured?(record, height)
    }

    /// A click selects unconditionally — it is a deliberate act, unlike a hover.
    func select(_ index: Int) {
        guard results.indices.contains(index) else { return }
        hoverArmed = true
        if selectedIndex != index { selectedIndex = index }
        syncPinnedPreview()
        updateVisualPrefetch(around: index)
    }

    func toggleChecked(_ id: UUID) {
        if checked.contains(id) { checked.remove(id) } else { checked.insert(id) }
    }

    func clearChecked() {
        if !checked.isEmpty { checked.removeAll() }
    }

    /// Whether every visible row is ticked — which is also what makes ⌘A a toggle rather
    /// than a one-way trip.
    var allChecked: Bool { !results.isEmpty && checked.count == results.count }

    /// ⌘A. Over the rows currently on screen, not over the whole history: what the
    /// batch bar then acts on is what the list is showing, which is the only set the
    /// user can see and check.
    func toggleSelectAll() {
        guard !results.isEmpty else { return }
        if allChecked {
            checked.removeAll()
        } else {
            checked = Set(results.map(\.id))
        }
    }

    func cycleFilter(backwards: Bool = false) {
        let all = PanelFilter.allCases
        guard let index = all.firstIndex(of: filter) else { return }
        let next = (index + (backwards ? -1 : 1) + all.count) % all.count
        filter = all[next]
    }

    func visualState(for record: ClipRecord) -> ClipVisualState {
        let request = visualRequest(for: record)
        guard let entry = visualStates[record.id], entry.identity == request.identity else {
            return .idle
        }
        return entry.state
    }

    /// Decode ceiling for a contact-sheet grid cell (up to ~145pt wide = 290px @2x).
    private static let gridPixelSize = 320
    /// Decode ceiling for a single-row image thumbnail (`maxWidth: 216pt` = 432px @2x).
    private static let rowPixelSize = 432
    /// Decode ceiling for the preview card at fit: reuses the 720px sidecar directly with
    /// zero full-payload disk read.
    private static let panePreviewPixelSize = ClipPreviewRequest.defaultMaxPixelSize
    /// Decode ceiling for the preview card once zoomed past `detailZoom`: decodes from
    /// the original payload for crisp zoomed inspection.
    private static let paneDetailPixelSize = 1024

    /// What the preview card's picture is, in its own larger pixel bucket (720px sidecar
    /// at fit, upgrading cleanly to 1024px original payload on zoom).
    func paneVisualState(for record: ClipRecord) -> ClipVisualState {
        guard let entry = paneVisualStates[record.id],
              entry.identity.id == record.id,
              entry.identity.digest == record.digest,
              entry.identity.kind == record.kind,
              entry.identity.hasThumbnail == record.hasThumbnail
        else { return .idle }
        return entry.state
    }

    /// Issues the preview card's decode for a record the card is showing.
    ///
    /// At fit (`highDetail == false`) this upgrades a 320px/432px row thumbnail to the
    /// 720px sidecar without reading the full payload; on zoom (`highDetail == true`) it
    /// upgrades seamlessly to 1024px from the original payload without flashing back to
    /// `.loading`.
    func paneVisualDidAppear(_ record: ClipRecord, highDetail: Bool = true) {
        guard isPanelVisible, record.kind == .image, !record.oversized else { return }
        let targetPixels = highDetail ? Self.paneDetailPixelSize : Self.panePreviewPixelSize
        let request = visualRequest(for: record, maxPixelSize: targetPixels)
        if let existing = paneVisualStates[record.id],
           existing.identity.id == record.id,
           existing.identity.digest == record.digest,
           existing.identity.hasThumbnail == record.hasThumbnail,
           existing.identity.maxPixelSize >= targetPixels {
            if case .ready = existing.state { return }
        }
        if let inFlight = paneVisualTokens[record.id],
           inFlight.identity == request.identity { return }
        paneVisualTokens.removeValue(forKey: record.id)?.token.cancel()

        let hasReadyLowerTier: Bool
        if let existing = paneVisualStates[record.id],
           existing.identity.id == record.id,
           existing.identity.digest == record.digest,
           case .ready = existing.state {
            hasReadyLowerTier = true
        } else {
            hasReadyLowerTier = false
        }
        weak var createdToken: ClipPreviewRequestToken?
        let token = visualPreviewCache.request(request) { [weak self] result in
            guard let self else { return }
            guard let active = self.paneVisualTokens[record.id],
                  active.identity == request.identity,
                  createdToken == nil || active.token === createdToken
            else { return }
            let generation = active.token.generation
            self.paneVisualTokens.removeValue(forKey: record.id)
            let state: ClipVisualState
            switch result {
            case .ready(let asset):
                state = .ready(asset)
            case .unavailable(let failure):
                // Never downgrade an already-ready 720px preview if a 1024px upgrade fails.
                if let current = self.paneVisualStates[record.id],
                   current.identity.digest == record.digest,
                   case .ready = current.state {
                    return
                }
                state = .unavailable(failure)
            }
            self.paneVisualStates[record.id] = VisualStateEntry(
                identity: request.identity, state: state, generation: generation
            )
            self.scheduleVisualCommit()
        }
        createdToken = token
        paneVisualTokens[record.id] = (request.identity, token)
        if !hasReadyLowerTier {
            paneVisualStates[record.id] = VisualStateEntry(
                identity: request.identity, state: .loading, generation: token.generation
            )
            scheduleVisualCommit()
        }
    }

    /// The card moved off this record. Its larger bitmap and any decode in flight go with
    /// it — a sweep down the list must not leave one per row crossed behind it.
    func paneVisualDidDisappear(_ record: ClipRecord) {
        paneVisualTokens.removeValue(forKey: record.id)?.token.cancel()
        if paneVisualStates.removeValue(forKey: record.id) != nil, isPanelVisible {
            scheduleVisualCommit()
        }
    }

    /// Says, once, that some thumbnail somewhere has changed.
    ///
    /// Coalescing rather than throttling: the commit is scheduled for the end of the
    /// current run loop turn, so a batch of decodes that all completed in the same turn
    /// costs one invalidation and a batch spread over two turns costs two. Nothing is
    /// delayed by it — the states themselves are already written when this is called.
    private func scheduleVisualCommit() {
        guard isPanelVisible, !visualCommitScheduled else { return }
        visualCommitScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.visualCommitScheduled = false
            guard self.isPanelVisible else { return }
            self.visualRevision &+= 1
        }
    }

    func visualDidAppear(_ record: ClipRecord) {
        guard record.kind == .image || record.kind == .files else { return }
        let becameVisible = visibleVisualIDs.insert(record.id).inserted
        // Prewarming lays the panel out while it is off screen, and laying a row out runs
        // its `onAppear`. Decoding thumbnails for a window nobody is looking at is disk
        // I/O and image decode spent on nothing — and the list it would be decoding is
        // the *stale* one, since `panelWillShow` has not run. The appearance is recorded
        // and the request is issued there instead.
        guard isPanelVisible else { return }
        beginVisualRequest(record, prefetch: false, newlyVisible: becameVisible)
    }

    /// Issues the requests that `visualDidAppear` withheld while the panel was away.
    ///
    /// Rows laid out during prewarm are still "appeared" as far as SwiftUI is concerned —
    /// `onAppear` does not run again for them when the window is finally shown — so
    /// without this a prewarmed panel would open with permanently empty thumbnails.
    private func resumeVisualRequestsForVisibleRows() {
        guard isPanelVisible, !visibleVisualIDs.isEmpty else { return }
        for id in visibleVisualIDs {
            guard let index = list.indexByID[id], results.indices.contains(index) else { continue }
            let record = results[index]
            guard record.kind == .image || record.kind == .files else { continue }
            beginVisualRequest(record, prefetch: false)
        }
    }

    func visualDidDisappear(_ record: ClipRecord) {
        visibleVisualIDs.remove(record.id)
        visibleVisualTokens.removeValue(forKey: record.id)?.cancel()
        if prefetchedVisualTokens[record.id] == nil {
            visualStates.removeValue(forKey: record.id)
        }
    }

    private func visualRequest(for record: ClipRecord) -> ClipPreviewRequest {
        let maxPixelSize: Int?
        if record.kind == .image {
            maxPixelSize = list.gridRecordIDs.contains(record.id)
                ? Self.gridPixelSize
                : Self.rowPixelSize
        } else {
            maxPixelSize = nil
        }
        return ClipPreviewRequest(
            record: record, generation: manager?.store.generation ?? 0,
            maxPixelSize: maxPixelSize
        )
    }

    private func visualRequest(
        for record: ClipRecord, maxPixelSize: Int
    ) -> ClipPreviewRequest {
        ClipPreviewRequest(
            record: record, generation: manager?.store.generation ?? 0,
            maxPixelSize: maxPixelSize
        )
    }

    private func beginVisualRequest(
        _ record: ClipRecord, prefetch: Bool, newlyVisible: Bool = false
    ) {
        let request = visualRequest(for: record)
        if let entry = visualStates[record.id], entry.identity == request.identity {
            switch entry.state {
            case .ready, .unavailable:
                if !prefetch && newlyVisible {
                    scheduleVisualCommit()
                }
                return
            case .idle, .loading:
                break
            }
            if prefetch {
                if prefetchedVisualTokens[record.id] != nil || visibleVisualTokens[record.id] != nil {
                    return
                }
            } else {
                if visibleVisualTokens[record.id] != nil { return }
                // Transfer ownership of an already in-flight prefetch token to the visible
                // map so we avoid issuing a duplicate request and prevent prefetch window
                // trimming from cancelling a still-visible row.
                if let inFlight = prefetchedVisualTokens.removeValue(forKey: record.id) {
                    visibleVisualTokens[record.id] = inFlight
                    if newlyVisible {
                        scheduleVisualCommit()
                    }
                    return
                }
            }
        }
        if prefetch {
            prefetchedVisualTokens.removeValue(forKey: record.id)?.cancel()
        } else {
            visibleVisualTokens.removeValue(forKey: record.id)?.cancel()
        }
        weak var createdToken: ClipPreviewRequestToken?
        let token = visualPreviewCache.request(request) { [weak self] result in
            guard let self else { return }
            let generation = createdToken?.generation
                ?? self.visualPreviewCache.currentEvictionGeneration
            if let createdToken {
                if self.visibleVisualTokens[record.id] === createdToken {
                    self.visibleVisualTokens.removeValue(forKey: record.id)
                }
                if self.prefetchedVisualTokens[record.id] === createdToken {
                    self.prefetchedVisualTokens.removeValue(forKey: record.id)
                }
            }
            guard self.visualRequestForVisibleRecord(id: record.id)?.identity == request.identity
            else { return }
            let state: ClipVisualState
            switch result {
            case .ready(let asset): state = .ready(asset)
            case .unavailable(let failure): state = .unavailable(failure)
            }
            self.visualStates[record.id] = VisualStateEntry(
                identity: request.identity, state: state, generation: generation
            )
            if self.visibleVisualIDs.contains(record.id) {
                self.scheduleVisualCommit()
            }
        }
        createdToken = token
        if prefetch {
            prefetchedVisualTokens[record.id] = token
        } else {
            visibleVisualTokens[record.id] = token
        }
        visualStates[record.id] = VisualStateEntry(
            identity: request.identity, state: .loading, generation: token.generation
        )
        if visibleVisualIDs.contains(record.id) {
            scheduleVisualCommit()
        }
    }

    private func visualRequestForVisibleRecord(id: UUID) -> ClipPreviewRequest? {
        guard let index = list.indexByID[id], results.indices.contains(index) else { return nil }
        return visualRequest(for: results[index])
    }

    private func updateVisualPrefetch(around index: Int) {
        guard isPanelVisible, !results.isEmpty else { return }
        let lower = max(0, index - 6)
        let upper = min(results.count - 1, index + 10)
        let desiredRecords = results[lower...upper].filter {
            $0.kind == .image || $0.kind == .files
        }
        let desiredIDs = Set(desiredRecords.map(\.id))
        for id in Array(prefetchedVisualTokens.keys) where !desiredIDs.contains(id) {
            prefetchedVisualTokens.removeValue(forKey: id)?.cancel()
        }
        for id in Array(visualStates.keys)
        where !desiredIDs.contains(id) && !visibleVisualIDs.contains(id) {
            visualStates.removeValue(forKey: id)
        }
        for record in desiredRecords { beginVisualRequest(record, prefetch: true) }
    }

    /// Past this the preview is cut short.
    ///
    /// SwiftUI lays out every character of a `Text` before it can draw the first line
    /// of it, and the cost grows faster than the length: measured on this pane, 7,650
    /// characters (a 20 KB entry) took 340ms, 4,000 took 96ms, 2,000 took 28ms and
    /// 1,200 took 13ms. At 340ms on the main thread the panel simply stops responding,
    /// and it was paying that on every selection change.
    ///
    /// 2,000 characters is about two screenfuls here — more than enough to recognise an
    /// entry by, which is all a preview owes anyone.
    private static let previewCharacterCap = 2_000

    private static let previewQueue = DispatchQueue(
        label: "com.indincys.hyper.clip.preview", qos: .userInitiated
    )

    /// Past this an entry's RTF is not rendered as styled text at all.
    ///
    /// `NSAttributedString(rtf:)` is main-thread-only — it is AppKit's own parser — so
    /// the whole cost lands on the frame that draws the preview. A quarter of a megabyte
    /// of RTF is already a long document by any measure, and anything larger falls back
    /// to the plain-text pane, which reads it off the main thread like everything else.
    private static let richTextByteCap = 256 * 1024

    /// The entries most recently read for the preview, so going back to one costs
    /// nothing.
    ///
    /// Keyed by the record and its digest, which is what the bytes on disk actually
    /// depend on — the same key `ClipPreviewCache` identifies a decode by. It was the
    /// store's *generation*, which moves on every history mutation: one copy made
    /// anywhere on the machine invalidated every entry in here, which is precisely the
    /// moment a panel is open and being read. Deliberately not keyed by the search terms
    /// either: the highlighting
    /// is a layer drawn over this text rather than part of it, so typing must not throw
    /// away a document that was just read off disk.
    ///
    /// Eight entries rather than one. One was the pointer's own reasoning — it is only
    /// ever on one row — and it is wrong about how a pointer actually moves: comparing
    /// two entries means going back and forth between them, and every crossing was a
    /// fresh authenticated read and plist decode of a file that had just been read. Eight
    /// is a screenful of the rows anyone hesitates between, and the text is already
    /// capped at two thousand characters an entry.
    private static let previewCacheLimit = 8
    private struct PreviewCacheKey: Hashable {
        let id: UUID
        /// Rewritten whenever the payload is, and by nothing else.
        let digest: String
    }
    private var previewCache: [PreviewCacheKey: ClipPreviewLoad] = [:]
    /// Least recently used first, so eviction is a look at the front of an eight-element
    /// array rather than a timestamp per entry.
    private var previewCacheOrder: [PreviewCacheKey] = []

    /// How the preview reads an entry's payload off disk. Injectable so the cache above
    /// can be tested without a store; called on `previewQueue`, never on the main
    /// thread, so anything installed here has to be safe to call from one worker.
    var previewPayloadReader: ((UUID) -> Data?)?

    private func cachedPreview(_ key: PreviewCacheKey) -> ClipPreviewLoad? {
        guard let hit = previewCache[key] else { return nil }
        if let position = previewCacheOrder.firstIndex(of: key) {
            previewCacheOrder.remove(at: position)
            previewCacheOrder.append(key)
        }
        return hit
    }

    private func cachePreview(_ load: ClipPreviewLoad, for key: PreviewCacheKey) {
        if previewCache[key] == nil { previewCacheOrder.append(key) }
        else if let position = previewCacheOrder.firstIndex(of: key) {
            previewCacheOrder.remove(at: position)
            previewCacheOrder.append(key)
        }
        previewCache[key] = load
        while previewCacheOrder.count > Self.previewCacheLimit {
            previewCache.removeValue(forKey: previewCacheOrder.removeFirst())
        }
    }

    private func clearPreviewCache() {
        previewCache.removeAll()
        previewCacheOrder.removeAll()
    }

    /// Reads an entry's payload off the main thread: at most `previewCharacterCap`
    /// characters of its text, and its RTF where it has some.
    ///
    /// `@MainActor` for the cache above all — the store's state and this cache both
    /// belong to the main thread, and only the file read and the decode are handed to
    /// `previewQueue`.
    @MainActor
    func previewPayload(for record: ClipRecord) async -> ClipPreviewLoad {
        guard let manager else { return ClipPreviewLoad(text: nil, rich: nil) }
        let key = PreviewCacheKey(id: record.id, digest: record.digest)
        if let cached = cachedPreview(key) { return cached }

        // File rows are owned by `ClipPreviewCache`: it reads the payload once, then
        // performs metadata/Quick Look on the same worker. Reading it here as well would
        // duplicate the most failure-prone I/O path on every hover.
        let wantsText = record.kind != .image && record.kind != .files && !record.oversized
        let wantsRich = record.kind == .richText && !record.oversized
        guard wantsText || wantsRich else { return ClipPreviewLoad(text: nil, rich: nil) }

        // Only the store's narrow, explicitly thread-safe read capability crosses over;
        // none of its mutable index state is touched away from the main thread.
        let store = ClipPreviewStoreAccess(store: manager.store)
        let customReader = previewPayloadReader
        let id = record.id
        let fallback = record.preview
        let cap = Self.richTextByteCap

        let load: ClipPreviewLoad = await withCheckedContinuation { continuation in
            Self.previewQueue.async {
                let payload: ClipPayload?
                if let customReader {
                    payload = customReader(id).flatMap(ClipPayloadCoder.decode)
                } else {
                    payload = store.payload(for: id)
                }
                guard let payload else {
                    continuation.resume(returning: ClipPreviewLoad(text: nil, rich: nil))
                    return
                }
                var text: PreviewText?
                if wantsText {
                    // Plain-text types only. The styled-text fallbacks in
                    // `plainText(from:)` go through NSAttributedString, whose HTML
                    // importer is main-thread-only and slow enough to stall the panel
                    // on its own; the stored preview line stands in for those.
                    let full = ClipCapture.plainTextOnly(from: payload) ?? fallback
                    let capped = full.count > Self.previewCharacterCap
                    text = PreviewText(
                        body: capped ? String(full.prefix(Self.previewCharacterCap)) : full,
                        truncated: capped
                    )
                }
                var rich: Data?
                if wantsRich {
                    let rtf = payload
                        .compactMap { $0[NSPasteboard.PasteboardType.rtf.rawValue] }.first
                    rich = rtf.flatMap { $0.count <= cap ? $0 : nil }
                }
                continuation.resume(returning: ClipPreviewLoad(text: text, rich: rich))
            }
        }

        cachePreview(load, for: key)
        return load
    }

    /// Parses RTF at most once per cached entry on the main thread and stores the
    /// rendered `AttributedString` back in `previewCache` (dropping the raw RTF bytes).
    func renderedRichText(
        for record: ClipRecord, from load: ClipPreviewLoad
    ) -> ClipRichText.Rendered? {
        if load.didRenderRich { return load.renderedRich }
        let key = PreviewCacheKey(id: record.id, digest: record.digest)
        if let cached = cachedPreview(key), cached.didRenderRich {
            return cached.renderedRich
        }
        guard let data = load.rich else { return nil }
        let rendered = ClipRichText.render(data)
        if var updated = previewCache[key] {
            updated.renderedRich = rendered
            updated.didRenderRich = true
            updated.rich = nil
            previewCache[key] = updated
        }
        return rendered
    }

    /// Hands an image entry to 预览.app.
    ///
    /// The payload is a plist on disk, not a file any other application can open, so the
    /// picture is written out to a temporary file first — in the background, because a
    /// full-resolution screenshot is megabytes and this runs from a click in the panel.
    /// The file is left for the system to collect: deleting it on a timer would race the
    /// application that is being asked to open it.
    func openImageExternally(_ record: ClipRecord) {
        guard let manager, record.kind == .image, !record.oversized else { return }
        let store = ClipPreviewStoreAccess(store: manager.store)
        let id = record.id
        let stem = "hyper-preview-\(UUID().uuidString)"

        Self.previewQueue.async {
            guard let payload = store.payload(for: id) else { return }
            // The stored bytes, written out under the extension they actually are —
            // never re-encoded. Re-drawing through `NSImage` would mean AppKit drawing
            // off the main thread for no gain, and would hand 预览 a *copy* of the
            // picture rather than the original the row is holding.
            let candidates = [
                (NSPasteboard.PasteboardType.png.rawValue, "png"),
                (UTType.jpeg.identifier, "jpg"),
                (UTType.heic.identifier, "heic"),
                (UTType.gif.identifier, "gif"),
                (NSPasteboard.PasteboardType.tiff.rawValue, "tiff"),
            ]
            for (type, ext) in candidates {
                guard let bytes = payload.compactMap({ $0[type] }).first else { continue }
                let destination = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("\(stem).\(ext)")
                guard (try? bytes.write(to: destination, options: .atomic)) != nil else { return }
                DispatchQueue.main.async { NSWorkspace.shared.open(destination) }
                return
            }
        }
    }

    func isQueued(_ id: UUID) -> Bool {
        queuedIDs.contains(id)
    }

    /// The number a row wears on the queue tab.
    ///
    /// Deliberately the row's own place in the list rather than its place in the whole
    /// queue: the same number is what ⌘n reaches, and with a query in the field a badge
    /// that disagreed with the shortcut beside it would be worse than one that counts
    /// only what is on screen.
    func queuePosition(at index: Int) -> Int? {
        filter == .queue ? index + 1 : nil
    }

    /// For the preview's per-format copy buttons. Routed through the manager so the
    /// write lands on the monitor's ignore list rather than in the history.
    func copyPlainString(_ string: String) {
        manager?.copyPlainString(string)
    }
}

// MARK: - Keyboard routing

/// Everything one key press means, before anything is done about it.
///
/// The panel takes its keys with a local `NSEvent` monitor, which runs *before* the
/// search field's own text system sees them — that is the only way ↑↓ and ↩ can belong
/// to the list while the field has focus. It also means the routing is a decision made
/// on the way past every keystroke the user types, and a decision made in the middle of
/// an `NSEvent` handler is one nothing can test. So it is a value in and a value out;
/// the handler below does no more than build the one and act on the other.
struct ClipPanelKeyInput: Equatable {
    var keyCode: UInt16
    var command = false
    var shift = false
    var option = false
    /// `charactersIgnoringModifiers` read as a number, for ⌘1…⌘9.
    var digit: Int?
    /// Whether an input method currently owns the keyboard — see `composing` below.
    var composing = false
    var queryIsEmpty = true
    /// Whether ← and → are a contact sheet's own rather than the preview's.
    var selectionInGrid = false
}

/// What the panel does with a key.
///
/// `passThrough` means the key was never ours: the search field, the text system or the
/// input method gets it untouched.
enum ClipPanelKeyAction: Equatable {
    case passThrough
    case moveVertically(Int, extending: Bool)
    case move(by: Int, extending: Bool)
    case moveToEdge(Int)
    case pinPreview
    case unpinPreview
    case toggleSelectAll
    case undoDelete
    /// ↩ / ⌤. What it does depends on a setting read at the moment it is pressed, which
    /// is why the two modifiers travel with it rather than being resolved here.
    case returnKey(option: Bool, command: Bool)
    case escape
    case cycleFilter(backwards: Bool)
    /// ⌘⌫ — delete, or leave the queue, depending on the tab.
    case deleteOrDequeue
    case toggleShortcuts
    case togglePin
    case copyOnly
    case clearQueue
    /// ⌘1…⌘9, zero-based.
    case pasteRow(Int)
}

enum ClipPanelKeyRouter {
    /// How many rows PgUp / PgDn move by.
    static let pageStep = 10

    /// The keys a Chinese, Japanese or Korean input method needs while it has a
    /// candidate window open.
    ///
    /// This is the bug: typing 「粘贴」 puts marked text in the field and opens the
    /// candidate list, and ↩ there means "take the highlighted candidate" — but the
    /// panel's monitor sees ↩ first, swallows it, and pastes the selected row instead.
    /// The same goes for ↑↓ walking the candidates, Esc dismissing them and Tab moving
    /// between pages of them. While there is marked text those keys are the input
    /// method's, and the only honest thing the panel can do is not be there.
    ///
    /// Command shortcuts are kept: ⌘ is not part of any composition, and a ⌘Z that
    /// stopped working because a candidate window happened to be open would be its own
    /// bug. Everything else falls through to the field, which is where a key the panel
    /// does not want goes anyway.
    static func belongsToInputMethod(_ input: ClipPanelKeyInput) -> Bool {
        input.composing && !input.command
    }

    static func action(for input: ClipPanelKeyInput) -> ClipPanelKeyAction {
        guard !belongsToInputMethod(input) else { return .passThrough }
        let command = input.command
        let shift = input.shift
        let option = input.option

        switch input.keyCode {
        case 126:  // up
            return command
                ? .moveToEdge(-1) : .moveVertically(-1, extending: shift)
        case 125:  // down
            return command
                ? .moveToEdge(1) : .moveVertically(1, extending: shift)
        // Page and Home / End. A ten-row step rather than a measured screenful: the list
        // scrolls the selection into view, so "a page" is a feel rather than a geometry,
        // and ten rows is about what the panel shows at once.
        case 116:  // page up
            return .move(by: -pageStep, extending: shift)
        case 121:  // page down
            return .move(by: pageStep, extending: shift)
        // Home and End only with an empty field, like ← and →: with something typed they
        // are the search box's own "start of line" / "end of line", and taking those away
        // would leave no way to get back to the front of a query to fix it. PgUp and PgDn
        // are left alone — a single-line field has nothing to page.
        case 115 where input.queryIsEmpty:  // home
            return .moveToEdge(-1)
        case 119 where input.queryIsEmpty:  // end
            return .moveToEdge(1)
        // ← and → open and close the preview — but only with an empty field, where they
        // are not the cursor keys of the search box the panel puts the focus in, and only
        // outside a contact sheet, where a line of thumbnails is exactly what those keys
        // are for. Inside one they step along the line; ↑↓ move between lines.
        case 124 where input.queryIsEmpty && !command && !option:  // right
            return input.selectionInGrid ? .move(by: 1, extending: shift) : .pinPreview
        case 123 where input.queryIsEmpty && !command && !option:  // left
            return input.selectionInGrid ? .move(by: -1, extending: shift) : .unpinPreview
        case 0 where command && input.queryIsEmpty:  // ⌘A
            // With something typed, ⌘A is the field's own "select all the text", which
            // is what anyone about to retype a query reaches for.
            return .toggleSelectAll
        case 6 where command:  // ⌘Z
            return .undoDelete
        case 36, 76:  // return, keypad enter
            return .returnKey(option: option, command: command)
        case 53:  // escape
            return .escape
        case 48:  // tab
            return .cycleFilter(backwards: shift)
        case 51 where command:  // ⌘⌫
            return .deleteOrDequeue
        // `?` — the shortcut sheet. Only with an empty field, because with a query in it
        // the same key is a character being typed.
        case 44 where shift && !command && !option && input.queryIsEmpty:
            return .toggleShortcuts
        case 35 where command:  // ⌘P
            return .togglePin
        case 8 where command:  // ⌘C
            return .copyOnly
        case 40 where command && shift:  // ⌘⇧K
            return .clearQueue
        default:
            break
        }

        // ⌘1 … ⌘9 — straight to the nth row, the fastest path for a known position.
        if command, let digit = input.digit, (1...9).contains(digit) {
            return .pasteRow(digit - 1)
        }
        return .passThrough
    }
}

/// Borderless, non-activating, and still able to take key focus — the combination a
/// launcher-style panel needs. Without `canBecomeKey` a borderless window can never
/// receive typing; without `.nonactivatingPanel` showing it would yank the whole
/// application forward and complicate getting focus back to where the paste has to go.
final class ClipboardPanel: NSPanel {
    /// Cleared while a paste needs the keyboard to reach the target application. A
    /// window that is still allowed to become key simply takes it straight back.
    var acceptsKey = true

    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }
}

/// The preview sits in a window of its own so it can extend past the list's edge
/// instead of permanently eating half of it. It must never take focus, or it would
/// pull the keyboard away from the search field the moment it appeared.
final class ClipboardPreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Hosting view that acts on the click that reaches it.
///
/// The panel deliberately floats over an application that stays active, so *every*
/// click into it is a "first mouse" click — and AppKit's default is to spend that
/// click on bringing the window forward and discard it. `NSHostingView` inherits that
/// default, which is why an untouched panel ignores the first click on any row and
/// only the keyboard appears to work.
private final class PanelHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    required init(rootView: Content) { super.init(rootView: rootView) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// The sheet a window of the panel is drawn on.
///
/// Liquid Glass where the system has it — macOS 26 and later — and the blurred material
/// with a tint over it everywhere else. The two are built differently because they *are*
/// different things: the glass is the system's own, with its own rim, its own highlight
/// and its own answer to whatever is behind it, and the only thing left to say to it is
/// which way to lean. The older sheet is two layers, a blur and the panel's colour laid
/// over it, with a hairline drawn around both.
///
/// Both carry the same two escape hatches. Under "reduce transparency" the tint layer
/// goes opaque and is the whole of the sheet, glass or not; under "increase contrast" the
/// outline is drawn at the palette's own width whatever the system would have done.
private final class PanelBackdrop: NSView {
    /// The panel's colour. On glass it is clear unless the sheet has gone opaque — the
    /// glass is tinted through its own property, which tints the *material* rather than
    /// laying a film over it.
    private let tint = NSView()
    /// What the content and the tint are clipped by, and what wears the outline.
    private let clip = NSView()
    private let effect: NSVisualEffectView?
    /// `NSGlassEffectView`, held untyped so the stored property does not need an
    /// availability of its own.
    private let glass: NSView?

    init(content: NSView, cornerRadius: CGFloat, theme: ClipPanelTheme) {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = cornerRadius
            glass.style = .regular
            self.glass = glass
            self.effect = nil
        } else {
            let effect = NSVisualEffectView()
            effect.blendingMode = .behindWindow
            self.effect = effect
            self.glass = nil
        }
        self.theme = theme
        super.init(frame: .zero)
        // Layer-backed so the swell the panel opens with has a layer to run on — see
        // `ClipboardPanelController.growIn` — and rounded itself, because the window's
        // shadow is cut from what the content view's own layer leaves opaque. The glass
        // rounds what it draws, but not the window: left square, the shadow is a
        // rectangle's, and its corners show as grey wedges outside the glass's.
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        clip.wantsLayer = true
        clip.layer?.cornerRadius = cornerRadius
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        tint.wantsLayer = true
        Self.pin(tint, in: clip)
        Self.pin(content, in: clip)

        if #available(macOS 26.0, *), let glass = glass as? NSGlassEffectView {
            Self.pin(glass, in: self)
            glass.contentView = clip
            // The glass places its content itself, and how is not documented. Pinning it
            // as well costs nothing where the two agree and is the only thing holding
            // the content to the sheet's edges where the glass merely centres it.
            clip.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                clip.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
                clip.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
                clip.topAnchor.constraint(equalTo: glass.topAnchor),
                clip.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
            ])
        } else if let effect {
            effect.wantsLayer = true
            effect.layer?.cornerRadius = cornerRadius
            effect.layer?.cornerCurve = .continuous
            effect.layer?.masksToBounds = true
            Self.pin(effect, in: self)
            Self.pin(clip, in: effect)
        }
        apply(theme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        for observer in keyObservers { NotificationCenter.default.removeObserver(observer) }
    }

    /// The face last applied, kept so the film can be redrawn when the window gains or
    /// loses the keyboard without anyone having to hand the palette over again.
    private var theme: ClipPanelTheme
    private var isBackdropVisible = true
    private var keyObservers: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for observer in keyObservers { NotificationCenter.default.removeObserver(observer) }
        keyObservers.removeAll()
        guard let window else { return }
        // Only Liquid Glass (macOS 26+) has an inactive face that needs the tint film
        // adjusted when key state changes. On earlier macOS, skip installing observers
        // altogether.
        guard glass != nil else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            keyObservers.append(
                NotificationCenter.default.addObserver(
                    forName: name, object: window, queue: .main
                ) { [weak self] _ in
                    self?.updateGlassInactiveFilm()
                }
            )
        }
        updateGlassInactiveFilm()
    }

    func setVisible(_ visible: Bool) {
        guard isBackdropVisible != visible else { return }
        isBackdropVisible = visible
        updateVisualEffectState()
    }

    private func updateGlassInactiveFilm() {
        guard glass != nil else { return }
        let film: Color
        if theme.opaque {
            film = theme.panelTint
        } else if window?.isKeyWindow == true {
            film = .clear
        } else {
            // See `ClipPanelTheme.inactiveFilm`.
            film = theme.inactiveFilm
        }
        tint.layer?.backgroundColor = NSColor(film).cgColor
    }

    private func updateVisualEffectState() {
        guard let effect else { return }
        effect.state = (theme.opaque || !isBackdropVisible) ? .inactive : .active
    }

    func apply(_ theme: ClipPanelTheme) {
        self.theme = theme
        if #available(macOS 26.0, *), let glass = glass as? NSGlassEffectView {
            // Nothing to tint once the sheet is opaque: the layer below is the whole of
            // its colour, and a tinted glass under it is work for nobody to see.
            glass.tintColor = theme.opaque ? nil : NSColor(theme.glassTint)
            updateGlassInactiveFilm()
            // The glass draws its own rim, and a hairline around it is a second edge a
            // point inside the first. Only the two settings that ask for an edge to be
            // *seen* put one back.
            let outlined = theme.opaque || theme.borderWidth > 1
            clip.layer?.borderWidth = outlined ? theme.borderWidth : 0
            clip.layer?.borderColor = NSColor(theme.panelBorder).cgColor
        } else if let effect {
            effect.material = theme.material
            updateVisualEffectState()
            tint.layer?.backgroundColor = NSColor(theme.panelTint).cgColor
            clip.layer?.borderWidth = theme.borderWidth
            clip.layer?.borderColor = NSColor(theme.panelBorder).cgColor
        }
    }

    private static func pin(_ view: NSView, in container: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}

/// What the preview window is placed from. Everything else the panel publishes leaves
/// the card exactly where it was — see `ClipboardPanelController.init`.
private struct PreviewPlacement: Equatable {
    var index: Int?
    var open: Bool
    var recordID: UUID?
    var recordDigest: String?
}

final class ClipboardPanelController {
    /// `ClipboardManager` owns this controller through its lazy panel property. Weak is
    /// required to keep that ownership acyclic and, unlike `unowned`, remains safe while
    /// AppKit/SwiftUI completion work drains after a test-scoped manager is released.
    private weak var manager: ClipboardManager?
    /// Not private so a test can drive the list the way the pointer does and read what
    /// the controller made of it. Nothing outside this file writes it.
    let model: ClipboardPanelModel

    private var panel: ClipboardPanel?
    private var previewPanel: ClipboardPreviewPanel?
    private let previewWindowState = PreviewWindowState(isShowing: false)
    private var panelIdleTeardownWorkItem: DispatchWorkItem?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private static let idleTeardownDelay: TimeInterval = 25
    /// Which side of the list the preview card goes on and how wide it may be, or nil
    /// when the screen has no room for it. Its height and its vertical placement follow
    /// the row being previewed — see `syncPreview`.
    private var previewColumn: (x: CGFloat, width: CGFloat)?
    /// The screen the list was last placed on, so the card can be kept inside it.
    private var previewBounds: NSRect = .zero
    /// The row the current anchor was taken for, and the anchor itself in screen
    /// coordinates. See `previewOrigin(height:in:)`.
    private var anchoredPreviewIndex: Int?
    private var previewAnchorY: CGFloat?
    /// Whether a text entry's row threw away line breaks worth showing, for the entries
    /// that has been found out for, by id and digest. See `previewDemand()`.
    private var hiddenLineBreaks: [String: Bool] = [:]
    private var lineBreakProbes: Set<String> = []
    /// How tall the pane's content measured for the entries it has been shown for, by
    /// `previewMeasureKey`. See `previewHeight(for:width:)`.
    private var measuredPreviewBodies: [String: CGFloat] = [:]
    private var previewHideWork: DispatchWorkItem?
    /// Whether the panel is meant to be up. `panel.isVisible` cannot answer that: it is
    /// true for the frames of the opening fade and false while a paste holds the window
    /// off screen with everything in it preserved, and what the preview has to follow is
    /// the intent rather than either of those.
    private var isOpen = false
    /// Fired once each time the panel actually leaves the screen, whoever took it there.
    ///
    /// `ClipboardManager.togglePanel` only knows about the two explicit paths; Escape, a
    /// completed paste and losing key all close the panel from in here, and the poller
    /// otherwise finds out at the next 1.5s sample. Owned by the manager, which is what
    /// keeps this controller alive, so the closure it installs must capture weakly.
    var didHide: (() -> Void)?
    private var cancellables: Set<AnyCancellable> = []
    private var keyMonitor: Any?
    private var mouseMonitor: Any?
    private var dragReleaseMonitor: Any?
    private var dragReleasePollWork: DispatchWorkItem?
    private var incomingDropTimeoutWork: DispatchWorkItem?
    private var awaitingIncomingDrop = false
    private var resignObserver: NSObjectProtocol?

    /// How long the panel takes to arrive and to leave, and why it left. Timings and
    /// verdicts only — never anything an entry says. "It feels slow" is otherwise a
    /// report with nothing to check it against:
    ///
    ///     log stream --level info --predicate 'category == "clipboard.panel"'
    private let log = Logger(subsystem: Hyper.subsystem, category: "clipboard.panel")

    /// Whether the primary button is down, and where the pointer is. Both are global
    /// queries that owe nothing to focus or to the event stream, which is why the drag
    /// exemption reads them rather than waiting for an event — and both are seams, so
    /// that a click somewhere else can be played to the panel without a mouse.
    var primaryButtonDown: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
    /// When the exemption in force began, for the log's account of how long it held.
    private var exemptionBegan: CFAbsoluteTime = 0

    /// Modifiers carried by the most recent click into the panel.
    private var clickModifiers: NSEvent.ModifierFlags = []
    /// Set while a paste deliberately hands the keyboard to the target application and
    /// means to keep the panel up regardless.
    private var suppressResignHide = false
    /// Set for as long as a row is being dragged out of the panel — see
    /// `beginDragExemption()`.
    private var dragInFlight = false
    /// Whether the current exemption was started by a resign rather than by one of our
    /// own rows leaving. The two end differently — see `endDragExemption()`.
    private var exemptionIsIncoming = false
    /// The system's "reduce motion" setting as of the last `show()`. Read once per
    /// appearance rather than per animation: it is a system-wide preference that changes
    /// about never, and the list's fade and the preview card's have to agree on it.
    private var motionReduced = false
    private var keyRestoreWork: DispatchWorkItem?
    /// Replays the exact operation that produced the visible failure. Kept by the
    /// controller rather than the model so view state stays value-only and testable.
    private var retryPasteAction: (() -> Void)?
    private var skipInvalidPasteAction: (() -> Void)?
    private var accessibilityPollTimer: Timer?
    /// Identifies the ordinary paste that currently owns the off-screen panel. It also
    /// prevents a second hotkey invocation from resetting that preserved state while the
    /// manager is still activating the target application.
    private var closingPasteToken: UUID?

    private let editor = ClipEditorController()

    /// The sheets both windows are drawn on, kept so a change of face can be applied to
    /// windows that already exist. Both windows are built at most once each.
    private var backdrops: [PanelBackdrop] = []
    /// The face in force. Resolved on every `show()` and by the header's own button.
    private var theme: ClipPanelTheme = .darkTheme

    /// The panel's corner. The rows inside it are rounded to 12 and sit 10pt in from the
    /// edge, so 22 is the radius at which the sheet's corner and the corner of the plate
    /// nearest it are the same curve drawn twice — which is what makes a rounded thing
    /// inside a rounded thing look fitted rather than dropped in.
    private static let cornerRadius: CGFloat = 22

    /// How long either window takes to arrive. Four frames at 60Hz: long enough not to
    /// pop, short enough that it is over before it can be watched. It was 0.11s for the
    /// list and its swell ran to 0.13s, which on a panel summoned dozens of times a day
    /// is a tenth of a second of waiting each time for something that is already there.
    private static let appearDuration: TimeInterval = 0.07

    /// Whoever was in front when the panel opened — the application a paste has to go
    /// back to. Captured before the panel appears, because afterwards it is too late.
    private var previousApp: NSRunningApplication?

    init(manager: ClipboardManager) {
        self.manager = manager
        self.model = ClipboardPanelModel(manager: manager)

        // The preview follows the selection, which anything from a keystroke to a hover
        // can move. It used to re-derive itself on *every* change the model reported,
        // which is a far larger set than the one it depends on: a thumbnail finishing,
        // a tab's count changing, a row being ticked all cost a window frame being
        // recomputed and compared. These five are the whole of what the card is placed
        // from — which row, and whether it should be up at all — and `removeDuplicates`
        // means the run of them that a single keystroke produces is one pass.
        let pointer = Publishers.CombineLatest3(
            model.$pointerOnList, model.$pointerInPreview, model.$previewPinned
        )
        Publishers.CombineLatest3(model.$previewIndex, pointer, model.$list)
            .map { index, pointer, list -> PreviewPlacement in
                let record = index.flatMap { list.records.indices.contains($0) ? list.records[$0] : nil }
                return PreviewPlacement(
                    index: index,
                    open: pointer.0 || pointer.1 || pointer.2,
                    recordID: record?.id,
                    // The card is sized to the row it describes, so a rewritten entry
                    // has to move it even though the row it is on has not.
                    recordDigest: record?.digest
                )
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncPreview() }
            .store(in: &cancellables)

        model.previewContentMeasured = { [weak self] record, height in
            self?.previewContentMeasured(record, height: height)
        }
        model.onDropCompleted = { [weak self] in
            self?.handleIncomingDropCompleted()
        }

        let pressure = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .main
        )
        pressure.setEventHandler { [weak self] in
            guard let self, !self.isOpen, self.closingPasteToken == nil else { return }
            self.tearDownMainPanel()
        }
        pressure.resume()
        memoryPressureSource = pressure
    }

    deinit {
        panelIdleTeardownWorkItem?.cancel()
        memoryPressureSource?.cancel()
        accessibilityPollTimer?.invalidate()
        keyRestoreWork?.cancel()
        previewHideWork?.cancel()
        dragReleasePollWork?.cancel()
        incomingDropTimeoutWork?.cancel()
        removeKeyMonitor()
        removeDragReleaseMonitor()
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    }

    var isVisible: Bool { panel?.isVisible ?? false }

    /// Whether the preview card is the window that is actually up. The model asking for
    /// one is a different fact — an entry the row has already shown in full never gets
    /// one, however long the pointer rests on it — so this is what the tests read.
    var isPreviewingCard: Bool { previewPanel?.isVisible ?? false }

    /// Where the list is, while it is up. Read by the tests that let go of a drag over it.
    var listFrame: NSRect? {
        guard let panel, panel.isVisible else { return nil }
        return panel.frame
    }

    /// Where the card is and how big, while it is up. Read by the tests that are about
    /// the card being cut to the entry it shows.
    var previewCardFrame: NSRect? {
        guard let previewPanel, previewPanel.isVisible else { return nil }
        return previewPanel.frame
    }

    /// Builds the window and lays its content out once, without showing it.
    ///
    /// The first `Hyper+Space` of a session pays for everything the panel is made of:
    /// an `NSPanel`, a visual-effect backdrop, an `NSHostingView`, and SwiftUI resolving
    /// the whole view tree — the header, the search field's AppKit control, the pill row
    /// — before a single row can be drawn. That is the one opening that feels slow, and
    /// it is entirely work that could have been done while nothing was waiting for it.
    ///
    /// Deliberately *only* construction. `panelWillShow()` is what resets the model, runs
    /// the search and starts the clock, and running that here would mean a panel opening
    /// onto a list built for a moment that has passed; the first-run card would likewise
    /// be marked shown by an appearance nobody saw. Neither is touched.
    ///
    /// Idempotent: called twice, the second call finds the window already built and does
    /// nothing. Safe after the panel has been shown for the same reason.
    func prewarm() {
        cancelIdleTeardown()
        guard panel == nil else { return }
        let panel = existingPanel()
        panel.setFrame(NSRect(origin: .zero, size: windowSize), display: false)
        // The layout is the point: `NSHostingView` builds its SwiftUI tree lazily, and a
        // window that exists but has never been measured has paid for almost none of it.
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    // MARK: - Show / hide

    /// `rememberingPreviousApp` is for the paths that reopen the panel after our own
    /// windows were in front — the editor, above all. Whoever was frontmost *then* is
    /// Hyper itself, and a paste that activated Hyper would go nowhere.
    func show(rememberingPreviousApp app: NSRunningApplication? = nil) {
        guard let manager else { return }
        // An edit in progress owns the screen. The list would appear over a window the
        // user is typing into, take the keyboard from it, and — being non-activating —
        // hand it back the moment anything else was clicked. The editor comes forward
        // instead; the list is one keystroke away again as soon as the edit is done.
        guard !editor.isVisible else {
            editor.bringToFront()
            return
        }
        guard closingPasteToken == nil else { return }
        let began = CFAbsoluteTimeGetCurrent()
        cancelIdleTeardown()

        previousApp = app ?? NSWorkspace.shared.frontmostApplication
        isOpen = true

        motionReduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // Before the panel is built, so a first appearance is drawn in the right face
        // rather than repainted a frame later.
        resolveAppearance()

        let panel = existingPanel()
        for backdrop in backdrops { backdrop.setVisible(true) }
        panel.appearance = theme.nsAppearance
        if model.reduceMotion != motionReduced { model.reduceMotion = motionReduced }
        // Read fresh on every appearance rather than observed: the panel opens often and
        // lives briefly, so the moment it comes up is late enough for any setting changed
        // while it was away.
        let shouldPasteOnReturn = manager.settings.returnActionMode == .paste
        if model.returnPastes != shouldPasteOnReturn {
            model.returnPastes = shouldPasteOnReturn
        }
        model.panelWillShow()
        // After `panelWillShow`, which resets everything the last appearance left behind.
        publishPasteTarget()
        position(panel)

        panel.alphaValue = motionReduced ? 1 : 0
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        if !motionReduced {
            // Eased out, so most of the way there is covered in the first frame or two:
            // the list is readable almost as soon as the key is down, and what is left
            // of the fade is only the edge being taken off its arrival.
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.appearDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
            growIn(panel)
        }

        installKeyMonitor()
        observeResign(panel)
        syncPreview()
        let elapsed = (CFAbsoluteTimeGetCurrent() - began) * 1000
        let rows = model.results.count
        log.info("panel shown in \(elapsed, format: .fixed(precision: 1))ms, \(rows) rows")
    }

    /// Tells the list which application ↩ will paste into.
    ///
    /// Hyper itself is filtered out rather than shown: the paths that reopen the panel
    /// over our own windows carry the *original* target forward, and the ones that do
    /// not have nowhere useful to paste anyway — a badge naming Hyper would be pointing
    /// at the panel the user is looking at.
    private func publishPasteTarget() {
        guard let app = previousApp,
              app.processIdentifier != NSRunningApplication.current.processIdentifier,
              let name = app.localizedName, !name.isEmpty
        else {
            model.setPasteTarget(name: nil, icon: nil)
            return
        }
        let icon = AppIconCache.shared.appIcon(
            bundleID: app.bundleIdentifier, resolvedURL: app.bundleURL
        ) ?? app.icon.map { AppIconCache.shared.rasterized($0) }
        model.setPasteTarget(name: name, icon: icon)
    }

    /// The barely-there swell under the fade: 0.98 to 1.
    ///
    /// On the content view's layer rather than on the window, because a window cannot be
    /// scaled — animating its frame instead would fight `position(_:)` for the same
    /// rectangle and move the list out from under the pointer. Added as an animation
    /// with no model change behind it, so it lands on the identity transform by itself
    /// and leaves nothing to undo. The cost of the shortcut is that the window's shadow,
    /// which the window server draws from the frame, does not scale with the content for
    /// the few frames this lasts — invisible at 2% under a fade from nothing.
    private func growIn(_ panel: NSPanel) {
        guard let layer = panel.contentView?.layer else { return }
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.98
        scale.toValue = 1.0
        scale.duration = Self.appearDuration
        scale.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(scale, forKey: "hyper.panelGrowIn")
    }

    /// Takes the panel off screen, synchronously and at once.
    ///
    /// There used to be a tenth of a second of fade here. Dismissing is the one thing
    /// the panel does that nobody watches: by the time it is asked for, the eye is
    /// already on whatever was clicked or on the text about to be pasted into, and a
    /// window still dissolving over it is the panel being slow to get out of the way.
    ///
    /// Synchronous also matters for anything that follows the hide with a synthetic
    /// keystroke. A non-activating panel does not activate the application, but while
    /// it is on screen it *does* hold the system keyboard focus — that is the whole
    /// point of the style. A ⌘V posted while it is still up is delivered to the panel's
    /// own search field, never to the target application, and nothing downstream can
    /// detect it: `NSWorkspace.frontmostApplication` names the target throughout,
    /// because a non-activating panel never changed it in the first place.
    func hide() {
        // Read before it is cleared: `hide()` is also reached defensively on paths where
        // the panel was never up (`stop()`, a second Escape), and those are not a
        // disappearance anyone needs to be told about.
        let wasOpen = isOpen
        let began = CFAbsoluteTimeGetCurrent()
        isOpen = false
        closingPasteToken = nil
        retryPasteAction = nil
        skipInvalidPasteAction = nil
        stopAccessibilityPolling()
        keyRestoreWork?.cancel()
        keyRestoreWork = nil
        suppressResignHide = false
        dragInFlight = false
        awaitingIncomingDrop = false
        exemptionIsIncoming = false
        dragReleasePollWork?.cancel()
        dragReleasePollWork = nil
        incomingDropTimeoutWork?.cancel()
        incomingDropTimeoutWork = nil
        removeDragReleaseMonitor()
        clickModifiers = []
        removeKeyMonitor()
        // Before the window goes: ordering it out is what makes it resign, and the
        // observer would answer that by calling straight back in here.
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        previewHideWork?.cancel()
        previewHideWork = nil

        // The windows first, the housekeeping after. Everything below this pair is work
        // for the *next* appearance — bitmaps released, caches dropped, the pasteboard
        // poll slowed down — and none of it should stand between the click and the
        // panel being gone.
        orderOutPanels()
        let offScreen = (CFAbsoluteTimeGetCurrent() - began) * 1000
        // Tear down the preview window immediately on hide: it only opens ≥90ms after
        // hover settle or on `→`, so reclaiming its glass/CA surfaces and preview tree
        // right away is imperceptible on reopen.
        tearDownPreviewPanel()
        previousApp = nil
        panel?.acceptsKey = true
        model.panelDidHide()
        scheduleIdleTeardown()
        if wasOpen {
            didHide?()
            log.info("panel hidden, off screen after \(offScreen, format: .fixed(precision: 1))ms")
        }
    }

    /// Both windows off screen, the card with the list rather than a frame behind it: a
    /// preview lingering beside a panel that has gone reads as a stray window.
    ///
    /// Each is asked whether it is up first. Ordering out a window that is not on screen
    /// looks free and is a round trip to the window server that waits for it to answer
    /// — longer, measured, than ordering out one that is — and the card is usually not
    /// up, so that was most of what closing the panel cost.
    private func orderOutPanels() {
        previewWindowState.setShowing(false)
        for backdrop in backdrops { backdrop.setVisible(false) }
        if let previewPanel, previewPanel.isVisible { previewPanel.orderOut(nil) }
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        // A hide that lands inside the opening fade would otherwise leave the window
        // part-way there for whoever puts it back without going through `show()`.
        panel.alphaValue = 1
    }

    private func tearDownPreviewPanel() {
        previewHideWork?.cancel()
        previewHideWork = nil
        previewWindowState.setShowing(false)
        anchoredPreviewIndex = nil
        previewAnchorY = nil
        guard let preview = previewPanel else { return }
        if preview.isVisible { preview.orderOut(nil) }
        if let backdrop = preview.contentView as? PanelBackdrop {
            backdrops.removeAll { $0 === backdrop }
        }
        preview.contentView = nil
        preview.close()
        self.previewPanel = nil
    }

    private func scheduleIdleTeardown() {
        panelIdleTeardownWorkItem?.cancel()
        guard panel != nil else {
            panelIdleTeardownWorkItem = nil
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.panelIdleTeardownWorkItem = nil
            guard !self.isOpen, self.closingPasteToken == nil else { return }
            self.tearDownMainPanel()
        }
        panelIdleTeardownWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleTeardownDelay, execute: work)
    }

    private func cancelIdleTeardown() {
        panelIdleTeardownWorkItem?.cancel()
        panelIdleTeardownWorkItem = nil
    }

    private func tearDownMainPanel() {
        cancelIdleTeardown()
        tearDownPreviewPanel()
        hiddenLineBreaks.removeAll(keepingCapacity: false)
        lineBreakProbes.removeAll(keepingCapacity: false)
        measuredPreviewBodies.removeAll(keepingCapacity: false)
        previousApp = nil
        model.panelDidUnload()
        guard let panel else {
            backdrops.removeAll()
            return
        }
        if panel.isVisible { panel.orderOut(nil) }
        panel.contentView = nil
        panel.close()
        self.panel = nil
        backdrops.removeAll()
    }

    /// Reads the config and the system, hands the result to the model, and repaints
    /// whatever chrome already exists. Called on the way up and from the ☾/☀ button.
    private func resolveAppearance() {
        let preference = manager?.settings.panelAppearanceMode ?? .system
        // Read on every appearance, like "reduce motion" and for the same reason: they
        // are system-wide settings that can move while the panel is away, and opening is
        // the natural moment to notice.
        let workspace = NSWorkspace.shared
        model.applyAppearance(
            preference,
            systemIsDark: ClipPanelSystemAppearance.isDark,
            reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
            increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast
        )
        model.persistAppearance = { [weak self] next in
            self?.manager?.updatePanelSettings { $0.panelAppearance = next.rawValue }
            self?.applyTheme()
        }
        applyTheme()
    }

    /// Repaints the sheet both windows are drawn on and the AppKit appearance they are
    /// stamped with, so the search field's editor and any menu opened from the header
    /// come out the same colour as the SwiftUI drawn beside them.
    private func applyTheme() {
        theme = model.theme
        // The appearance first: the glass takes its own light or dark from the window it
        // is in, and a tint applied over the previous face is a frame of the wrong sheet.
        panel?.appearance = theme.nsAppearance
        previewPanel?.appearance = theme.nsAppearance
        for backdrop in backdrops { backdrop.apply(theme) }
    }

    private func existingPanel() -> ClipboardPanel {
        if let panel { return panel }

        let panel = ClipboardPanel(
            contentRect: NSRect(origin: .zero, size: windowSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        decorate(panel)
        // Dragging the list would leave the preview behind, and a launcher that is
        // dismissed on the next click has nothing to gain from being movable.
        panel.isMovableByWindowBackground = false
        panel.contentView = chrome(ClipboardPanelView(model: model, actions: makeActions()))
        self.panel = panel
        return panel
    }

    private func existingPreviewPanel() -> ClipboardPreviewPanel {
        if let previewPanel { return previewPanel }

        let panel = ClipboardPreviewPanel(
            contentRect: NSRect(origin: .zero, size: windowSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        decorate(panel)
        // Left interactive on purpose: a long entry's preview scrolls, and its text is
        // selectable. Clicking it cannot dismiss the list, because this panel never
        // becomes key and so the list never resigns.
        panel.contentView = chrome(
            ClipboardPreviewView(model: model, windowState: previewWindowState)
        )
        previewPanel = panel
        return panel
    }

    private func decorate(_ panel: NSPanel) {
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    /// The rounded sheet both windows share, wrapped around a SwiftUI root — see
    /// `PanelBackdrop` for what it is made of.
    private func chrome<Content: View>(_ content: Content) -> NSView {
        let hosting = PanelHostingView(rootView: content)
        // Without this the hosting view publishes SwiftUI's fitting size as its
        // intrinsic size, and because it is pinned to the content view those become
        // required constraints on the window: a long history then stretches the panel
        // to the height of the whole list instead of scrolling inside it. The windows
        // size themselves in `position(_:)`; the content has to live within that.
        hosting.sizingOptions = []
        let backdrop = PanelBackdrop(
            content: hosting, cornerRadius: Self.cornerRadius, theme: theme
        )
        backdrop.setVisible(isOpen)
        backdrops.append(backdrop)
        return backdrop
    }

    /// Sizes are fixed per appearance rather than content-driven: a launcher that changes
    /// shape as you type is hard to aim at, and one row of history should not produce a
    /// different window than a thousand. Which of the three it is comes from the settings
    /// and is read on the way up, so changing it takes effect at the next opening without
    /// anything having to observe it. Only a screen too small to hold it shrinks it.
    /// Both windows are the same shape — the preview reads as the list's other half
    /// rather than as a different kind of thing.
    private var windowSize: NSSize {
        guard let manager else { return NSSize(width: 400, height: 800) }
        let dimensions = manager.settings.panelDimensions
        return NSSize(width: dimensions.width, height: dimensions.height)
    }

    private static let windowGap: CGFloat = 10
    /// How close to the screen's edges either window may be placed.
    private static let screenMargin: CGFloat = 12

    /// The preview is a card now, not a second column.
    ///
    /// It used to match the list's width and height, which made the pair read as two
    /// halves of one window — and meant a hover over a two-word entry opened five hundred
    /// points of mostly empty glass. It is summoned by a hover and describes exactly one
    /// row, so it is sized to that row's content and placed beside it. 460pt holds around
    /// thirty-four CJK characters a line — half again the old 300pt card, because the
    /// thing a preview is actually for is the picture, and a picture read at 300pt is a
    /// thumbnail of a thumbnail.
    private static let previewWidth: CGFloat = 460

    /// The narrowest it may be squeezed to rather than not appear at all, on a display
    /// with barely any room to the side of the list. Half again the old 240pt too: a card
    /// that cannot show the picture is not a preview, it is a label.
    private static let minPreviewWidth: CGFloat = 360

    /// The tallest the card may grow. Past this a preview stops being a glance and
    /// becomes a document, which is what 「打开」 and the paste itself are for.
    private static let maxPreviewHeight: CGFloat = 560

    /// Opens on whichever screen the pointer is on — a menu bar panel that appeared on
    /// the laptop display while you were working on the external one would be worse than
    /// useless — and where on that screen the settings say.
    ///
    /// Only the list is placed. The preview is the exception rather than the rule now
    /// that it takes a hover to summon, so placing the pair as one would leave the list
    /// permanently off to one side for the sake of a window that is usually absent.
    private func position(_ panel: NSPanel) {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }

        let wanted = windowSize
        let size = NSSize(
            width: min(wanted.width, visible.width - 40),
            height: min(wanted.height, visible.height - 40)
        )
        if model.panelWidth != size.width { model.panelWidth = size.width }
        let origin = origin(for: size, in: visible)
        let x = origin.x
        panel.setFrame(NSRect(origin: origin, size: size), display: false)

        // To the right by preference, to the left if that is where the room is — at the
        // card's own width where it fits, and squeezed down to `minPreviewWidth` where it
        // does not. Only a side with room for neither is given up on. Where the card sits
        // *vertically* is settled per appearance, in `syncPreview`, because it follows
        // the row being pointed at.
        let toRight = x + size.width + Self.windowGap
        let leftEdge = x - Self.windowGap
        let rightRoom = (visible.maxX - Self.screenMargin) - toRight
        let leftRoom = leftEdge - (visible.minX + Self.screenMargin)

        if rightRoom >= Self.previewWidth {
            previewColumn = (x: toRight, width: Self.previewWidth)
        } else if leftRoom >= Self.previewWidth {
            previewColumn = (x: leftEdge - Self.previewWidth, width: Self.previewWidth)
        } else if rightRoom >= Self.minPreviewWidth {
            previewColumn = (x: toRight, width: rightRoom.rounded(.down))
        } else if leftRoom >= Self.minPreviewWidth {
            let width = leftRoom.rounded(.down)
            previewColumn = (x: leftEdge - width, width: width)
        } else {
            previewColumn = nil
        }
        previewBounds = visible
        // So the shortcut sheet can stop offering a key that has nowhere to put its
        // window.
        let hasPreview = previewColumn != nil
        if model.previewAvailable != hasPreview { model.previewAvailable = hasPreview }
    }

    /// What the card's footer costs it: the hairline, and one line of metadata with its
    /// padding. See `ClipboardPreviewView.metadata(for:)`.
    private static let previewFooterHeight: CGFloat = 35

    /// The shortest a card is ever drawn. Two lines of text and the footer under them:
    /// anything smaller is a tooltip, and reads as the card having failed to open.
    private static let minPreviewBody: CGFloat = 64

    /// How tall the card has to be for this entry.
    ///
    /// Two answers, in order of preference.
    ///
    /// The real one is the height the pane's content *measured* once it was laid out,
    /// which the pane reports through `ClipboardPanelModel.reportPreviewContentHeight`.
    /// It is the only honest answer for text: how tall a paragraph is depends on where
    /// its line breaks are, and the record does not know. The first version of this
    /// guessed from the length of `record.preview` — which is the entry with every run
    /// of whitespace, newlines included, squeezed to a single space. Sixteen names on
    /// sixteen lines were sixty-one characters, sixty-one characters are two lines, and
    /// so a list of sixteen names opened a card two lines tall with a scroller in it.
    /// Every short-lined entry did the same, which is why the card looked as though it
    /// had been given one fixed height.
    ///
    /// The estimate below is what the card opens at for the frame or two before that
    /// measurement exists, and what the kinds that do not scroll are sized by for good.
    /// Nothing is measured here: the pane's content is laid out by SwiftUI regardless,
    /// and reading the height it came to costs one preference per entry shown, not a
    /// hosting view fitted on every published change.
    private func previewHeight(for record: ClipRecord, width: CGFloat) -> CGFloat {
        let footer = Self.previewFooterHeight
        if let measured = measuredPreviewBodies[previewMeasureKey(record, width: width)] {
            let body = min(max(measured.rounded(.up), Self.minPreviewBody), Self.maxPreviewHeight)
            return body + footer
        }
        let body: CGFloat
        if record.oversized {
            body = 150
        } else {
            switch record.kind {
            case .image:
                let pixelWidth = CGFloat(record.pixelWidth ?? 0)
                let pixelHeight = CGFloat(record.pixelHeight ?? 0)
                let ratio = pixelWidth > 0 && pixelHeight > 0 ? pixelHeight / pixelWidth : 0.72
                body = min(max((width * ratio).rounded(), 150), Self.maxPreviewHeight)
            case .files:
                body = CGFloat(min(max(record.fileCount ?? 1, 1), 6)) * 30 + 58
            case .color:
                body = 214
            case .url:
                body = 156
            case .text, .richText:
                // Only a starting point — see above. Derived from the column's own width
                // rather than a fixed count, because the card is squeezed down to
                // `minPreviewWidth` on a narrow display.
                let perLine = max(12, Int((width - 36) / 13.5))
                let lines = Int(ceil(Double(record.preview.count) / Double(perLine)))
                body = CGFloat(min(max(lines, 2), 15)) * 20 + 32
            }
        }
        return min(body + footer, Self.maxPreviewHeight + footer)
    }

    /// What a measurement is filed under: the entry, what it currently says, and how
    /// wide it was laid out. An entry rewritten in the editor keeps its id and changes
    /// its digest, and a card squeezed onto a narrower display wraps differently — in
    /// both cases the old number describes a paragraph that is no longer there.
    private func previewMeasureKey(_ record: ClipRecord, width: CGFloat) -> String {
        "\(record.id.uuidString)|\(record.digest)|\(Int(width))"
    }

    /// The pane has laid an entry's content out and says how tall it is.
    private func previewContentMeasured(_ record: ClipRecord, height: CGFloat) {
        guard let column = previewColumn else { return }
        let key = previewMeasureKey(record, width: column.width)
        // To the point, because that is what the card is sized to: text settling by a
        // fraction as its highlight lands is not a reason to move a window.
        let rounded = height.rounded(.up)
        guard measuredPreviewBodies[key] != rounded else { return }
        // A few hundred numbers at most, and only ever for rows the pointer rested on —
        // but a history that is walked all day should not grow a table all day either.
        if measuredPreviewBodies.count > 256 { measuredPreviewBodies.removeAll(keepingCapacity: true) }
        measuredPreviewBodies[key] = rounded
        // Only the entry on screen moves the window. A report for a row the pointer has
        // already left is still worth keeping — it is right for the next visit.
        guard model.previewRecord?.id == record.id else { return }
        // On the next turn of the run loop. This arrives from inside the pane's own
        // layout pass, and resizing the window that pass belongs to before it has
        // finished is asking AppKit to lay the same view out re-entrantly.
        DispatchQueue.main.async { [weak self] in self?.syncPreview() }
    }

    /// Where the card's top edge goes: level with the row it describes.
    ///
    /// The pointer is the row, which is why this is read from the mouse rather than from
    /// any geometry the list would have to publish per row. Captured once per previewed
    /// row so that reaching *for* the card does not make it slide away from under the
    /// pointer, and kept inside the screen.
    private func previewOrigin(height: CGFloat, in visible: NSRect) -> CGFloat {
        if model.previewIndex != anchoredPreviewIndex {
            anchoredPreviewIndex = model.previewIndex
            if model.pointerOnList { previewAnchorY = NSEvent.mouseLocation.y }
        }
        // Nothing has been pointed at — the keyboard opened this with `→`. The list's own
        // top edge is the only honest answer, and it is where the selection usually is.
        let anchor = previewAnchorY ?? (panel?.frame.maxY ?? visible.maxY) - 40
        let top = min(max(anchor + 12, visible.minY + height + Self.screenMargin), visible.maxY - Self.screenMargin)
        return top - height
    }

    /// Where the list's bottom-left corner goes, in the screen coordinates AppKit uses —
    /// y counts up from the bottom. The arithmetic itself lives in `ClipPanelPlacement`,
    /// which is where it can be tested without a display.
    private func origin(for size: NSSize, in visible: NSRect) -> NSPoint {
        ClipPanelPlacement.origin(
            mode: manager?.settings.panelPositionMode ?? .fallback,
            size: size,
            pointer: NSEvent.mouseLocation,
            visible: visible,
            screenMargin: Self.screenMargin,
            gap: Self.windowGap
        )
    }

    /// Whether the card should be up, as far as can be told.
    private enum PreviewDemand {
        case wanted
        /// Nothing is being pointed at, or what is has no more to say than its row did.
        case unwanted
        /// A text entry that fits its row, whose own text has not been read yet — so
        /// whether its row flattened a list is not known. Settled a moment later.
        case pending
    }

    /// The card is for what the list could not finish saying. A text entry of three
    /// lines or fewer is all there, already, in its row — opening four hundred points
    /// of window beside it to repeat those same three lines is the panel explaining
    /// something the eye has read. Pictures and the rest still need it: a thumbnail is
    /// not the picture, and a row's own line is not the whole of a link or a colour.
    ///
    /// Two things a row cannot finish: an entry longer than three lines, which it cuts
    /// off, and an entry laid out on more lines than that, which it runs together. The
    /// first is known from the record. The second needs the entry's text, which is read
    /// off the main thread the first time the pointer settles on it and remembered.
    private func previewDemand() -> PreviewDemand {
        guard isOpen, model.previewOpen, previewColumn != nil,
              let record = model.previewRecord
        else { return .unwanted }
        if ClipRowTextMetrics.needsPreview(record, panelWidth: model.panelWidth) { return .wanted }
        guard !record.oversized else { return .unwanted }

        let key = "\(record.id.uuidString)|\(record.digest)"
        if let known = hiddenLineBreaks[key] { return known ? .wanted : .unwanted }
        // One read per entry, however many times the question is asked before it lands.
        guard lineBreakProbes.insert(key).inserted else { return .pending }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.lineBreakProbes.remove(key) }
            // The same read the card itself makes, and cached by the model — so an entry
            // that does turn out to want the card has already paid for its content.
            let loaded = await self.model.previewPayload(for: record)
            if self.hiddenLineBreaks.count > 256 {
                self.hiddenLineBreaks.removeAll(keepingCapacity: true)
            }
            self.hiddenLineBreaks[key] = loaded.text.map {
                ClipRowTextMetrics.hidesLineBreaks($0.body)
            } ?? false
            // Only for the entry still being pointed at. The answer is kept either way.
            guard self.model.previewRecord?.id == record.id else { return }
            self.syncPreview()
        }
        return .pending
    }

    /// Brings the preview up while the pointer is on either window, and takes it away
    /// shortly after the pointer leaves both.
    private func syncPreview() {
        let demand = previewDemand()

        guard demand == .wanted else {
            guard previewPanel?.isVisible == true else {
                previewWindowState.setShowing(false)
                return
            }
            // The pointer is still here and has moved on to a row with nothing more to
            // say: the card goes now. It used to be left to the deferred close below,
            // which then declined to close it because the pointer was still on the list
            // — so the card stayed up at the size and place of the row before, showing
            // the entry after. That is the card that "had one fixed height".
            if demand == .unwanted, isOpen, model.previewOpen {
                previewHideWork?.cancel()
                previewHideWork = nil
                previewWindowState.setShowing(false)
                (previewPanel?.contentView as? PanelBackdrop)?.setVisible(false)
                previewPanel?.orderOut(nil)
                return
            }
            // Closing is deferred: reaching for the preview means crossing the gap
            // between the windows, and for those few frames the pointer is on neither.
            guard previewHideWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                self?.previewHideWork = nil
                guard let self, self.previewDemand() != .wanted else { return }
                self.previewWindowState.setShowing(false)
                (self.previewPanel?.contentView as? PanelBackdrop)?.setVisible(false)
                self.previewPanel?.orderOut(nil)
            }
            previewHideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
            return
        }

        previewHideWork?.cancel()
        previewHideWork = nil

        guard let panel, let column = previewColumn, let record = model.previewRecord
        else { return }
        previewWindowState.setShowing(true)
        let preview = existingPreviewPanel()
        (preview.contentView as? PanelBackdrop)?.setVisible(true)
        preview.appearance = theme.nsAppearance
        // Re-placed on every pass, not only on the way up: the card is sized to the row
        // it describes, so it has to move and resize as the pointer walks the list.
        let height = previewHeight(for: record, width: column.width)
        let frame = NSRect(
            x: column.x,
            y: previewOrigin(height: height, in: previewBounds),
            width: column.width,
            height: height
        )
        let appearing = !preview.isVisible
        // Placed, not animated. A card that eases towards the row the pointer is on is a
        // card permanently a few frames behind the pointer — it reads as the panel
        // lagging, which is exactly what an animation meant to look smooth should not do.
        // It also cost an `NSAnimationContext` per published change, which is every row
        // crossed and every thumbnail that finishes loading.
        if appearing || preview.frame != frame {
            preview.setFrame(frame, display: false)
        }
        guard appearing else { return }
        preview.alphaValue = motionReduced ? 1 : 0
        preview.orderFrontRegardless()
        if !motionReduced {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.appearDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                preview.animator().alphaValue = 1
            }
        }
        // Ordering the preview up must not cost the list its keyboard focus.
        panel.makeKeyAndOrderFront(nil)
    }

    private func observeResign(_ panel: NSPanel) {
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in self?.panelResignedKey() }
    }

    /// The list stopped being the key window. Not private, so a test can play a click
    /// somewhere else to the panel without needing a second application to click in.
    func panelResignedKey() {
        // Clicking anywhere else means the user is done with the panel — unless the
        // panel itself just handed the keyboard over so a paste could land, or a row
        // is on its way out under the pointer.
        guard isOpen, !suppressResignHide, !dragInFlight else { return }
        // A resign that arrives with the button still down is not a click that is
        // over: it is the *start* of something, and what it usually starts is a drag.
        // That is the whole reason dragging a file into the list was impossible —
        // picking it up in Finder activates Finder, the panel resigns, and the list is
        // gone long before the pointer arrives with anything in it. So the panel waits
        // for the release and then decides the way a drag *out* does: still over the
        // panel, it stays; let go anywhere else, the user is done with it. The cost is
        // that an ordinary click elsewhere dismisses on mouse-up rather than
        // mouse-down — and it has to be *only* that; see `beginDragExemption`.
        guard !primaryButtonDown() else {
            log.info("panel resigned key with the button down; waiting for the release")
            beginDragExemption(incoming: true)
            return
        }
        log.info("panel resigned key; hiding")
        hide()
    }

    // MARK: - Actions

    private func makeActions() -> ClipboardPanelActions {
        ClipboardPanelActions(
            paste: { [weak self] plainText in self?.paste(plainTextOnly: plainText) },
            pasteKeepingOpen: { [weak self] in self?.paste(plainTextOnly: false, keepingPanelOpen: true) },
            pasteAs: { [weak self] mode in
                self?.paste(plainTextOnly: mode == .plainText, pasteAs: mode)
            },
            pasteTransformed: { [weak self] transform in
                self?.paste(plainTextOnly: true, transform: transform)
            },
            copyOnly: { [weak self] in self?.copyOnly() },
            // Whatever ↩ currently means — see `performReturnAction()`.
            returnAction: { [weak self] in self?.performReturnAction() },
            // Through the same guard ⌥↩ goes through, so the batch bar's button and the
            // key it advertises cannot mean two different things on the queue tab.
            enqueue: { [weak self] in self?.enqueueSelected() },
            delete: { [weak self] in self?.deleteSelected() },
            dequeue: { [weak self] in self?.dequeueSelected() },
            togglePin: { [weak self] in self?.togglePin() },
            clearQueue: { [weak self] in
                self?.manager?.clearQueue()
                ClipboardHUD.shared.show("队列已清空", symbol: "trash")
            },
            removeFromQueue: { [weak self] id in self?.manager?.removeFromQueue(id) },
            moveInQueue: { [weak self] id, up in self?.manager?.moveInQueue(id, up: up) },
            toggleShortcuts: { [weak self] in
                guard let self else { return }
                // The first-run card and the shortcut sheet share one layer and the card
                // wins it, so toggling the sheet from under the card would flip something
                // nobody can see — and the hint bar's `?` sits below the overlay, where it
                // is perfectly clickable while the card is up. The card goes first, which
                // is also what the `?` key does.
                self.model.dismissOnboarding()
                self.model.showingShortcuts.toggle()
            },
            toggleChecked: { [weak self] id in self?.model.toggleChecked(id) },
            togglePinRow: { [weak self] index in self?.act(onRow: index) { $0.togglePin($1.id) } },
            deleteRow: { [weak self] index in self?.act(onRow: index) { $0.delete($1.id) } },
            dequeueRow: { [weak self] index in self?.dequeueRow(index) },
            selectIndex: { [weak self] index in self?.model.select(index) },
            activateRow: { [weak self] index in self?.activateRow(index) },
            hoverIndex: { [weak self] index in self?.model.hover(index) },
            hoverEnded: { [weak self] index in self?.model.hoverEnded(index) },
            edit: { [weak self] in self?.editSelected() },
            dragBegan: { [weak self] record in
                guard let self else { return NSItemProvider() }
                self.beginDragExemption()
                self.model.beginRowDrag(record.id)
                // On 收藏 with an empty field a row drag *is* the reorder: every row the
                // pointer crosses rewrites the band's order on the way past. Carrying the
                // row's content as well would mean a drag aimed at another application
                // could be accepted there — and the reorder it left strewn behind it,
                // already written to disk, was never asked for. So that page hands over a
                // provider no other application can read.
                guard !self.model.canReorderPinned else {
                    return self.reorderProvider(for: record)
                }
                guard let manager = self.manager else { return NSItemProvider() }
                return ClipDragItem.provider(for: record, store: manager.store)
            },
            movePinnedRow: { [weak self] destination in self?.movePinnedRow(to: destination) },
            reorderPinned: { [weak self] index, up in self?.reorderPinned(index, up: up) },
            saveDropped: { [weak self] providers in self?.saveDropped(providers) },
            dismissOnboarding: { [weak self] in self?.model.dismissOnboarding() },
            retryPaste: { [weak self] in self?.retryPaste() },
            skipInvalidPaste: { [weak self] in self?.skipInvalidPaste() },
            openAccessibilitySettings: { [weak self] in
                self?.openAccessibilitySettings()
            },
            dismissPasteIssue: { [weak self] in
                self?.retryPasteAction = nil
                self?.skipInvalidPasteAction = nil
                self?.stopAccessibilityPolling()
                self?.suppressResignHide = false
                self?.model.dismissPasteIssue()
            },
            close: { [weak self] in self?.hide() }
        )
    }

    /// The row buttons' way in: act on the row that was clicked, and on nothing else.
    ///
    /// Deliberately not through `actionTargets`, which the keys and the batch bar go
    /// through: with rows ticked, that would answer a click on one row's trash with the
    /// deletion of a dozen others. The selection still follows the click, because a
    /// button that acted somewhere other than where the highlight then sits would leave
    /// the panel describing a row it did not touch.
    private func act(onRow index: Int, _ body: (ClipboardManager, ClipRecord) -> Void) {
        guard let manager, model.results.indices.contains(index) else { return }
        model.select(index)
        body(manager, model.results[index])
    }

    // MARK: - Dragging out

    /// What a row on the 收藏 tab drags: nothing anyone else can take.
    ///
    /// Both representations are `.ownProcess`, so the drag is legible inside this
    /// application and empty outside it — every other application refuses it, and the
    /// reorder can only ever end where it started. The text is registered because the
    /// list's own drop targets are declared over `ClipDropIntake.acceptedTypes` and would
    /// not otherwise see the drag at all; the private identifier is the same marker
    /// `ClipDragItem` puts on every row that leaves the list, which is how the drop
    /// targets tell a row of ours from something dragged in.
    private func reorderProvider(for record: ClipRecord) -> NSItemProvider {
        let provider = NSItemProvider()
        let preview = record.preview
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .ownProcess
        ) { completion in
            completion(Data(preview.utf8), nil)
            return nil
        }
        provider.registerDataRepresentation(
            forTypeIdentifier: ClipDragItem.privateTypeIdentifier, visibility: .ownProcess
        ) { completion in
            completion(Data(record.id.uuidString.utf8), nil)
            return nil
        }
        return provider
    }

    /// A drag out of the panel takes the keyboard with it: the window it passes over
    /// becomes key, and `didResignKey` would tear the list down mid-drag. So the hide is
    /// suspended for the duration.
    ///
    /// There is no completion to hang that on. SwiftUI's `.onDrag` hands back an item
    /// provider and never says another word, and the drag runs its own event loop, so a
    /// mouse-up monitor is not reliably delivered either. `NSEvent.pressedMouseButtons` is
    /// a global query that owes nothing to focus or to the event stream, which makes
    /// polling it the one account of "the button came back up" that cannot be starved.
    ///
    /// `incoming` marks the exemption a *resign* started rather than one of our own rows
    /// leaving: the button went down somewhere else entirely. That is sometimes a file on
    /// its way here, but far more often it is simply a click — on the desktop, on another
    /// window — or a selection being dragged through another application's text, which
    /// has nothing to do with the panel and must not keep it pinned over everything else
    /// for half a minute. So that path is held to ten seconds and has to show something
    /// for itself when it ends; see `endDragExemption`.
    ///
    /// The release is watched at the display's own pace. It used to be sampled every
    /// 0.06s, and an incoming exemption then waited a further 0.3s for a drop to finish
    /// arriving before it would decide anything — so clicking the desktop to dismiss the
    /// panel, which is the commonest thing this path ever sees, took a third of a second
    /// to do what it was always going to do. That wait is only owed to a release *over
    /// the panel*: a drop cannot be delivered to a window the pointer is not on.
    private func beginDragExemption(incoming: Bool = false) {
        guard !dragInFlight else { return }
        dragInFlight = true
        awaitingIncomingDrop = false
        exemptionIsIncoming = incoming
        exemptionBegan = CFAbsoluteTimeGetCurrent()
        model.clearDropCompleted()

        // A global `.leftMouseUp` monitor delivers instant 0ms dismissal on ordinary
        // click-away, while the coarse fallback poll covers AppKit drag loops whose
        // nested event loop swallows mouse-up events as well as synthetic test pointers.
        removeDragReleaseMonitor()
        dragReleaseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) {
            [weak self] _ in
            guard let self, self.dragInFlight, !self.awaitingIncomingDrop else { return }
            guard !self.primaryButtonDown() else { return }
            self.handleDragButtonReleased(incoming: incoming)
        }

        // Half a minute for a drag this panel started, ten seconds for one it only
        // overheard — so a drag whose release is somehow never observed costs a bounded
        // wait rather than a panel that can no longer be dismissed.
        let deadline = Date().addingTimeInterval(incoming ? 10 : 30)
        scheduleDragReleasePoll(incoming: incoming, deadline: deadline)
    }

    /// Coarser fallback poll: 50ms for the first 300ms (covering quick synthetic clicks),
    /// then ramping down to 150ms for longer drags instead of 60 Hz polling.
    private func scheduleDragReleasePoll(incoming: Bool, deadline: Date) {
        dragReleasePollWork?.cancel()
        let elapsed = CFAbsoluteTimeGetCurrent() - exemptionBegan
        let interval: TimeInterval = elapsed < 0.3 ? 0.05 : 0.15
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.dragInFlight, !self.awaitingIncomingDrop else { return }
            self.dragReleasePollWork = nil
            if !self.primaryButtonDown() || Date() > deadline {
                self.handleDragButtonReleased(incoming: incoming)
            } else {
                self.scheduleDragReleasePoll(incoming: incoming, deadline: deadline)
            }
        }
        dragReleasePollWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work)
    }

    private func handleDragButtonReleased(incoming: Bool) {
        removeDragReleaseMonitor()
        dragReleasePollWork?.cancel()
        dragReleasePollWork = nil
        guard dragInFlight, !awaitingIncomingDrop else { return }
        guard incoming, pointerIsOverPanels else {
            endDragExemption()
            return
        }
        awaitIncomingDrop()
    }

    /// The button came up over the panel during an exemption a resign started, so
    /// something may be on its way in. Resolves immediately when `noteDropCompleted()`
    /// fires, or after a single 300ms timeout with zero polling.
    private func awaitIncomingDrop() {
        guard dragInFlight else { return }
        if model.dropCompletedDuringExemption {
            endDragExemption()
            return
        }
        awaitingIncomingDrop = true
        incomingDropTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.incomingDropTimeoutWork = nil
            self.awaitingIncomingDrop = false
            self.endDragExemption()
        }
        incomingDropTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func handleIncomingDropCompleted() {
        guard dragInFlight, awaitingIncomingDrop else { return }
        incomingDropTimeoutWork?.cancel()
        incomingDropTimeoutWork = nil
        awaitingIncomingDrop = false
        endDragExemption()
    }

    private func removeDragReleaseMonitor() {
        if let dragReleaseMonitor { NSEvent.removeMonitor(dragReleaseMonitor) }
        dragReleaseMonitor = nil
    }

    /// Whether the pointer is on the list or on the card beside it.
    private var pointerIsOverPanels: Bool {
        let pointer = pointerLocation()
        if panel?.frame.contains(pointer) == true { return true }
        return previewPanel?.isVisible == true && previewPanel?.frame.contains(pointer) == true
    }

    /// Where the pointer let go decides what the panel does next.
    ///
    /// Back inside the panel means the drag was abandoned, so the list takes its keyboard
    /// back and stays. Anywhere else the content has been delivered and the panel has done
    /// its job — and it has to be told so explicitly, because it stopped being the key
    /// window while the hide was suspended and no second `didResignKey` is coming.
    ///
    /// An `incoming` exemption is judged more harshly. It was started by a mouse-down we
    /// never saw the beginning of, so "the pointer ended up over the panel" proves nothing
    /// — a text selection dragged past the list ends exactly like that, and taking the
    /// keyboard back there would steal it from whatever the user is actually working in.
    /// It has to have delivered something: a drop the list took, or a drag of our own that
    /// began while it was running. Otherwise the resign stands and the panel goes.
    private func endDragExemption() {
        guard dragInFlight else { return }
        dragInFlight = false
        awaitingIncomingDrop = false
        dragReleasePollWork?.cancel()
        dragReleasePollWork = nil
        incomingDropTimeoutWork?.cancel()
        incomingDropTimeoutWork = nil
        removeDragReleaseMonitor()
        let incoming = exemptionIsIncoming
        exemptionIsIncoming = false
        let delivered = model.dropCompletedDuringExemption
        let ownDrag = model.draggingID != nil
        model.clearDropCompleted()
        model.endRowDrag()
        guard isOpen, let panel else { return }

        let overPanels = pointerIsOverPanels
        let held = (CFAbsoluteTimeGetCurrent() - exemptionBegan) * 1000
        // A drag of our own is judged on where it ended. One the panel only overheard
        // also has to have brought something — see above.
        let keeps = overPanels && (!incoming || delivered || ownDrag)
        log.info(
            """
            button released after \(held, format: .fixed(precision: 0))ms: \
            incoming \(incoming), over panel \(overPanels), delivered \(delivered), \
            own drag \(ownDrag), panel \(keeps ? "stays" : "hides", privacy: .public)
            """
        )
        guard keeps else {
            hide()
            return
        }
        panel.makeKeyAndOrderFront(nil)
    }

    // MARK: - Dragging in

    /// The live half of the 收藏 reorder: the row in flight takes the place of the row the
    /// pointer has just crossed onto, and the whole band's ranks are rewritten with it.
    ///
    /// Called on every crossing rather than once when the button comes up, which is what
    /// makes the list rearrange under the pointer instead of jumping when it is released.
    /// The guard is what keeps that honest — the list is only the band itself on the 收藏
    /// tab with an empty field, and anywhere else these indices would mean nothing.
    private func movePinnedRow(to destination: Int) {
        guard let manager else { return }
        guard model.canReorderPinned, let source = model.draggingIndex,
              source != destination, model.results.indices.contains(destination)
        else { return }
        manager.movePinned(from: source, to: destination)
    }

    /// The 收藏 tab's 上移 / 下移: the same move a drag makes, one step at a time, for
    /// anyone not driving the panel with a pointer — and the only way VoiceOver has of
    /// making it at all, since a drag is not something it can perform.
    private func reorderPinned(_ index: Int, up: Bool) {
        guard let manager else { return }
        guard model.canReorderPinned, model.results.indices.contains(index) else { return }
        let destination = up ? index - 1 : index + 1
        guard model.results.indices.contains(destination) else { return }
        manager.movePinned(from: index, to: destination)
    }

    /// Something was dragged in from another application. Reading it is asynchronous, so
    /// the row appears a beat after the pointer lets go — which is also when the HUD says
    /// it did.
    private func saveDropped(_ providers: [NSItemProvider]) {
        ClipDropIntake.read(providers) { [weak self] payload, kind in
            self?.manager?.saveDropped(payload: payload, kind: kind)
        }
    }

    // MARK: - Editing

    /// Opens the editor on the selected entry.
    ///
    /// The panel goes away first rather than staying up behind it. The editor has to be a
    /// real key window to be typed into, which means activating Hyper, which means the
    /// list would resign and hide anyway — and two overlapping windows for one edit is a
    /// worse picture than one. What happens afterwards depends on the button: "保存并粘贴"
    /// goes straight down the paste path and never brings the list back, because pasting
    /// is what closing the panel would have led to anyway; "仅保存" and "取消" reopen it,
    /// with the original target application remembered across the round trip.
    private func editSelected() {
        guard let manager else { return }
        guard let record = model.selected, !record.oversized,
              record.kind == .text || record.kind == .url
        else { return }

        let id = record.id
        let app = previousApp
        let fallback = record.preview
        let store = ClipPreviewStoreAccess(store: manager.store)
        let controller = ClipPreviewWeakBox(self)
        hide()
        // An old 20 MB text entry is legal. Authentication, plist decode and extraction
        // therefore happen on the preview worker rather than freezing the click that
        // opens the editor; only the finished String returns to AppKit.
        ClipPreviewCache.performBackground {
            let text = store.payload(for: id)
                .flatMap(ClipCapture.plainTextOnly) ?? fallback
            DispatchQueue.main.async {
                controller.value?.showEditor(text: text, id: id, restoring: app)
            }
        }
    }

    private func showEditor(text: String, id: UUID, restoring app: NSRunningApplication?) {
        editor.show(text: text) { [weak self] outcome in
            guard let self, let manager = self.manager else { return }
            switch outcome {
            case .cancelled:
                self.reopen(restoring: app)
            case .saved(let newText, false):
                manager.updateText(id: id, newText: newText)
                self.reopen(restoring: app)
            case .saved(let newText, true):
                guard let updated = manager.updateText(id: id, newText: newText) else {
                    self.reopen(restoring: app)
                    return
                }
                // Hyper is the active application at this point — the editor made it so.
                // Hand the front back before the keystroke goes out.
                NSApp.deactivate()
                app?.activate(options: [])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    self.manager?.paste(
                        records: [updated], merged: false, plainTextOnly: false, activating: app
                    )
                }
            }
        }
    }

    /// Puts the list back after the editor, with focus where it was before.
    private func reopen(restoring app: NSRunningApplication?) {
        NSApp.deactivate()
        app?.activate(options: [])
        // A beat for the activation to land: the panel is non-activating, so it has to
        // arrive over an application that is already frontmost or it will look as though
        // Hyper itself is in front.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.show(rememberingPreviousApp: app)
        }
    }

    /// A click landed on a row. What it does depends on the modifiers held at the time:
    /// ⌘ pastes and leaves the panel up so the next one can follow, ⌥ ticks the row for
    /// a merged paste, and a plain click pastes and closes.
    private func activateRow(_ index: Int) {
        model.select(index)
        let flags = modifiersHeld()
        // Consumed, so a click whose flags never arrived cannot inherit the last one's.
        // Falling back to "no modifiers" costs at most a panel that closes when it could
        // have stayed; inheriting a stale ⌘ would leave it open when it should close.
        clickModifiers = []
        if flags.contains(.command) {
            paste(plainTextOnly: false, keepingPanelOpen: true)
        } else if flags.contains(.option) {
            guard model.results.indices.contains(index) else { return }
            model.toggleChecked(model.results[index].id)
        } else {
            // A plain click is the pointer's ↩, so it means whatever ↩ means. ⌘-click and
            // ⌥-click are unaffected: they name what they do rather than deferring to a
            // default, and there is nothing for the setting to swap them with.
            performReturnAction()
        }
    }

    /// The modifiers on the click currently being handled.
    ///
    /// Deliberately not `NSEvent.modifierFlags`. While the panel is up the application
    /// is active but *not* frontmost — the menu bar still belongs to the application
    /// behind — so the window server delivers modifier-key events there and they never
    /// reach us, leaving that global permanently stale. That is why ⌘ appeared to go to
    /// the application behind the panel.
    ///
    /// Not `CGEventSource.flagsState` either, tempting as a focus-independent read is:
    /// `Paster.sendPaste` synthesizes ⌘V without a matching modifier release, so the
    /// session state latches "command held" afterwards and every later plain click
    /// reads as a ⌘-click. The event's own flags are stamped by the window server when
    /// the click happens, owe nothing to focus, and cannot be poisoned that way.
    private func modifiersHeld() -> NSEvent.ModifierFlags { clickModifiers }

    private func paste(
        plainTextOnly: Bool, keepingPanelOpen: Bool = false,
        transform: PasteTransform? = nil, pasteAs: PasteAsMode? = nil
    ) {
        guard !keepingPanelOpen else {
            pasteKeepingPanelOpen(
                plainTextOnly: plainTextOnly, transform: transform, pasteAs: pasteAs
            )
            return
        }
        let targets = model.actionTargets
        guard !targets.isEmpty else { return }
        beginClosingPaste(
            targets: targets, plainTextOnly: plainTextOnly, transform: transform, pasteAs: pasteAs,
            activating: previousApp
        )
    }

    /// Hands the keyboard back without throwing the panel state away. The window still
    /// disappears synchronously, exactly as the successful path always has, but the
    /// model, query, selection, monitors and target application remain available until
    /// the manager reports whether the transaction crossed its honest success boundary.
    private func beginClosingPaste(
        targets: [ClipRecord], plainTextOnly: Bool, transform: PasteTransform?,
        pasteAs: PasteAsMode?,
        activating app: NSRunningApplication?,
        batchPolicy: ClipboardBatchPolicy = .allOrNothing
    ) {
        guard !targets.isEmpty, let panel else { return }
        stopAccessibilityPolling()
        model.dismissPasteIssue()
        retryPasteAction = nil
        skipInvalidPasteAction = nil
        keyRestoreWork?.cancel()
        keyRestoreWork = nil
        suppressResignHide = true
        panel.acceptsKey = false
        previewHideWork?.cancel()
        previewHideWork = nil
        // This is intentionally not `hide()`: a rejected transaction must be able to
        // restore this exact query and multi-selection instead of opening a reset panel.
        orderOutPanels()
        let token = UUID()
        closingPasteToken = token

        let merged = targets.count > 1
        // The same hand-off beat as before. Removing it would change which application
        // receives a fast paste even though the transaction plumbing itself is sound.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            guard let self, let manager = self.manager else { return }
            manager.paste(
                records: targets, merged: merged, plainTextOnly: plainTextOnly,
                activating: app, transform: transform, pasteAs: pasteAs,
                batchPolicy: batchPolicy
            ) { [weak self] result in
                guard let self else { return }
                guard self.closingPasteToken == token else { return }
                self.closingPasteToken = nil
                if result.succeeded {
                    self.model.clearChecked()
                    // The window is already off-screen, so this only commits lifecycle
                    // cleanup. No fade or extra activation is introduced on success.
                    self.hide()
                } else {
                    self.restorePanel(
                        after: result,
                        retry: { [weak self] in
                            self?.beginClosingPaste(
                                targets: targets, plainTextOnly: plainTextOnly,
                                transform: transform, pasteAs: pasteAs, activating: app,
                                batchPolicy: batchPolicy
                            )
                        },
                        skipInvalid: { [weak self] in
                            self?.beginClosingPaste(
                                targets: targets, plainTextOnly: plainTextOnly,
                                transform: transform, pasteAs: pasteAs, activating: app,
                                batchPolicy: .skipInvalid
                            )
                        }
                    )
                }
            }
        }
    }

    /// Pastes and leaves the panel where it is, so several entries can be sent one after
    /// another without reopening it.
    ///
    /// The hard part is that the panel has to genuinely hand the keyboard over first.
    /// The ordinary paste gets that for free by taking the panel off screen; this one
    /// cannot, so it asks and then *waits to be sure*. Asking alone is not enough:
    ///
    ///   * `withApplicationFrontmost` is no help here. It waits on
    ///     `NSWorkspace.frontmostApplication`, which names the target application the
    ///     entire time the panel holds the keyboard — so it sees nothing to wait for and
    ///     fires the keystroke almost immediately.
    ///   * A panel that may still become key takes the focus straight back, which is why
    ///     `acceptsKey` is cleared for the duration.
    ///
    /// Send the ⌘V too early and it lands on the panel instead, where nothing handles it
    /// — that is the beep, and the paste that never arrives.
    private func pasteKeepingPanelOpen(
        plainTextOnly: Bool, transform: PasteTransform? = nil, pasteAs: PasteAsMode? = nil
    ) {
        let targets = model.actionTargets
        guard !targets.isEmpty, let panel else { return }
        beginKeepingOpenPaste(
            targets: targets, plainTextOnly: plainTextOnly, transform: transform, pasteAs: pasteAs,
            activating: previousApp, panel: panel
        )
    }

    private func beginKeepingOpenPaste(
        targets: [ClipRecord], plainTextOnly: Bool, transform: PasteTransform?,
        pasteAs: PasteAsMode?,
        activating app: NSRunningApplication?, panel: ClipboardPanel,
        batchPolicy: ClipboardBatchPolicy = .allOrNothing
    ) {
        let merged = targets.count > 1
        stopAccessibilityPolling()
        model.dismissPasteIssue()
        retryPasteAction = nil
        skipInvalidPasteAction = nil

        keyRestoreWork?.cancel()
        keyRestoreWork = nil
        suppressResignHide = true

        panel.acceptsKey = false
        NSApp.deactivate()
        app?.activate(options: [])

        whenKeyboardReleased { [weak self, weak panel] released in
            guard let self, let manager = self.manager, let panel else { return }
            // If it never let go, fall back to what always works: off screen for the
            // keystroke, and straight back afterwards.
            if !released { panel.orderOut(nil) }
            manager.paste(
                records: targets, merged: merged, plainTextOnly: plainTextOnly,
                activating: app, transform: transform, pasteAs: pasteAs,
                batchPolicy: batchPolicy
            ) { [weak self, weak panel] result in
                guard let self else { return }
                if result.succeeded {
                    // The panel is still up, so this is the only confirmation there is —
                    // `ClipboardHUD` is for the actions that take the window away with
                    // them. It names the application because 连续粘贴 fires several of
                    // these in a row into a target the list is covering.
                    self.model.flash(Self.pasteConfirmation(count: targets.count, app: app))
                    self.model.clearChecked()
                    self.retryPasteAction = nil
                    self.model.dismissPasteIssue()
                } else {
                    self.presentPasteIssue(
                        result,
                        retry: { [weak self, weak panel] in
                            guard let self, let panel else { return }
                            self.beginKeepingOpenPaste(
                                targets: targets, plainTextOnly: plainTextOnly,
                                transform: transform, pasteAs: pasteAs,
                                activating: app, panel: panel,
                                batchPolicy: batchPolicy
                            )
                        },
                        skipInvalid: { [weak self, weak panel] in
                            guard let self, let panel else { return }
                            self.beginKeepingOpenPaste(
                                targets: targets, plainTextOnly: plainTextOnly,
                                transform: transform, pasteAs: pasteAs,
                                activating: app, panel: panel,
                                batchPolicy: .skipInvalid
                            )
                        }
                    )
                }
                self.scheduleKeyRestore(reshowing: !released)
            }
        }
    }

    /// What the toast says after a paste that left the panel up.
    private static func pasteConfirmation(count: Int, app: NSRunningApplication?) -> String {
        let what = count > 1 ? "已粘贴 \(count) 条" : "已粘贴"
        guard let name = app?.localizedName, !name.isEmpty else { return what }
        return "\(what) → \(name)"
    }

    /// Polls briefly for the panel to stop being the key window. Focus changes are
    /// asynchronous, and the one notification that would report this — `didResignKey` —
    /// is exactly what this path suppresses.
    private func whenKeyboardReleased(_ body: @escaping (Bool) -> Void) {
        var attempts = 0
        func check() {
            guard let panel else { return body(false) }
            if !panel.isKeyWindow { return body(true) }
            attempts += 1
            guard attempts < 15 else { return body(false) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: check)
        }
        check()
    }

    /// Takes the keyboard back once the paste has landed, so Escape and the search field
    /// work again — and so clicking away closes the panel as it should.
    private func scheduleKeyRestore(reshowing: Bool) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.keyRestoreWork = nil
            self.suppressResignHide = false
            guard self.isOpen, let panel = self.panel else { return }
            panel.acceptsKey = true
            if reshowing { panel.orderFrontRegardless() }
            panel.makeKeyAndOrderFront(nil)
            // The window has the keyboard back; the field inside it has to be told, or
            // 连续粘贴 leaves a panel that is up, key, and cannot be typed into.
            self.model.requestSearchFocus()
        }
        keyRestoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Restores an ordinary paste that temporarily took the panel off screen. No model
    /// reset occurs, so query text, highlighted row and checked rows remain exactly as
    /// they were when the operation began.
    private func restorePanel(
        after result: ClipboardOperationResult, retry: @escaping () -> Void,
        skipInvalid: @escaping () -> Void
    ) {
        presentPasteIssue(result, retry: retry, skipInvalid: skipInvalid)
        guard isOpen, let panel else { return }
        cancelIdleTeardown()
        for backdrop in backdrops { backdrop.setVisible(true) }
        panel.acceptsKey = true
        panel.alphaValue = 1
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        // Restored, not reopened: the query and the selection are exactly as they were,
        // and so the field has to be given the keyboard back explicitly.
        model.requestSearchFocus()
        syncPreview()
        // `orderOut` posts resign asynchronously. Keep the exemption through the next
        // main turn so that stale notification cannot immediately hide the repaired UI.
        DispatchQueue.main.async { [weak self] in self?.suppressResignHide = false }
    }

    private func presentPasteIssue(
        _ result: ClipboardOperationResult, retry: @escaping () -> Void,
        skipInvalid: (() -> Void)? = nil
    ) {
        retryPasteAction = retry
        skipInvalidPasteAction = skipInvalid
        model.presentPasteIssue(result)
    }

    private func retryPaste() {
        guard let retry = retryPasteAction else { return }
        // The closure installs itself again only if the retry also fails. Clearing first
        // prevents a double activation from replaying an operation already in flight.
        retryPasteAction = nil
        skipInvalidPasteAction = nil
        model.dismissPasteIssue()
        retry()
    }

    private func skipInvalidPaste() {
        guard model.pasteIssue?.offersSkipInvalid == true,
              let skip = skipInvalidPasteAction else { return }
        retryPasteAction = nil
        skipInvalidPasteAction = nil
        model.dismissPasteIssue()
        skip()
    }

    /// Keeps the failed transaction available while System Settings is in front and
    /// notices the grant without requiring an app restart or a fresh panel invocation.
    private func openAccessibilitySettings() {
        stopAccessibilityPolling()
        suppressResignHide = true
        Permissions.requestTrust()
        Permissions.openAccessibilitySettings()

        let startedAt = CFAbsoluteTimeGetCurrent()
        scheduleAccessibilityPoll(startedAt: startedAt, interval: 0.6, tolerance: 0.2)
    }

    private func scheduleAccessibilityPoll(
        startedAt: CFAbsoluteTime, interval: TimeInterval, tolerance: TimeInterval
    ) {
        accessibilityPollTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            if Permissions.accessibilityStatus() == .granted {
                self.stopAccessibilityPolling()
                self.model.noteAccessibilityPermissionGranted()
                guard self.isOpen, let panel = self.panel else { return }
                panel.acceptsKey = true
                panel.makeKeyAndOrderFront(nil)
                panel.orderFrontRegardless()
                DispatchQueue.main.async { [weak self] in self?.suppressResignHide = false }
                return
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - startedAt
            if elapsed >= 300 {
                // Hard 5-minute ceiling so the poller can never spin forever.
                self.stopAccessibilityPolling()
                self.suppressResignHide = false
                return
            }
            if interval < 2.0, elapsed >= 30 {
                // Back off after 30s once the immediate post-click grant window passes.
                self.scheduleAccessibilityPoll(
                    startedAt: startedAt, interval: 2.0, tolerance: 0.5
                )
            }
        }
        timer.tolerance = tolerance
        accessibilityPollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopAccessibilityPolling() {
        accessibilityPollTimer?.invalidate()
        accessibilityPollTimer = nil
    }

    private func copyOnly() {
        guard let record = model.selected else { return }
        copy(record: record)
    }

    private func copy(record: ClipRecord) {
        guard let manager else { return }
        stopAccessibilityPolling()
        model.dismissPasteIssue()
        retryPasteAction = nil
        skipInvalidPasteAction = nil
        let result = manager.copyToClipboard(record, plainTextOnly: false)
        if result.succeeded {
            hide()
        } else {
            presentPasteIssue(result) { [weak self] in self?.copy(record: record) }
        }
    }

    /// Whether ↩ pastes or only copies, as the settings have it. Read at the moment the
    /// key is pressed rather than cached, so a change made while the panel is up takes
    /// effect on the very next Return.
    private var returnPastes: Bool {
        manager?.settings.returnActionMode == .paste
    }

    /// ↩ under 「仅复制并关闭面板」. The same targets the paste would have taken, put on
    /// the clipboard instead of sent — including the merge, which is the whole of what a
    /// multi-row paste does before the keystroke.
    private func copySelected() {
        let targets = model.actionTargets
        guard !targets.isEmpty else { return }
        copy(targets: targets)
    }

    private func copy(
        targets: [ClipRecord], batchPolicy: ClipboardBatchPolicy = .allOrNothing
    ) {
        guard let manager else { return }
        stopAccessibilityPolling()
        model.dismissPasteIssue()
        retryPasteAction = nil
        skipInvalidPasteAction = nil
        let result = targets.count > 1
            ? manager.copyMerged(targets, batchPolicy: batchPolicy)
            : manager.copyToClipboard(targets[0], plainTextOnly: false)
        if result.succeeded {
            model.clearChecked()
            hide()
        } else {
            presentPasteIssue(
                result,
                retry: { [weak self] in
                    self?.copy(targets: targets, batchPolicy: batchPolicy)
                },
                skipInvalid: { [weak self] in
                    self?.copy(targets: targets, batchPolicy: .skipInvalid)
                }
            )
        }
    }

    /// What ↩ and a plain click do, whichever way round the setting has them.
    private func performReturnAction() {
        if returnPastes {
            paste(plainTextOnly: false)
        } else {
            copySelected()
        }
    }

    private func enqueue() {
        guard let manager else { return }
        let targets = model.actionTargets
        guard !targets.isEmpty else { return }
        manager.enqueue(targets.map(\.id))
        model.clearChecked()
        ClipboardHUD.shared.show(
            "已加入队列 · 共 \(manager.queue.count) 条",
            // One row is named; a batch is counted, because a summary of five entries
            // would only be a summary of the first.
            detail: targets.count == 1 ? targets[0].preview : "本次加入 \(targets.count) 条",
            symbol: "text.append",
            style: .success
        )
    }

    /// ⌥↩. On the queue tab it is deliberately inert: every row there is already in the
    /// queue, and `enqueue` would move the selection to the back of the dispensing order
    /// — a silent reshuffle, reported by the HUD as an addition. Reordering is what the
    /// context menu's 上移 / 下移 are for, which is why this only says so.
    private func enqueueSelected() {
        guard model.filter == .queue else {
            enqueue()
            return
        }
        guard !model.actionTargets.isEmpty else { return }
        ClipboardHUD.shared.show("已在队列中", symbol: "text.append")
    }

    /// ⌘⌫ on the queue tab. The entries stay in the history — this is a reordering
    /// surface, and the one destructive key in the panel should not quietly mean two
    /// different things depending on which tab is open.
    private func dequeueSelected() {
        guard let manager else { return }
        let targets = model.actionTargets
        guard !targets.isEmpty else { return }
        for record in targets { manager.removeFromQueue(record.id) }
        model.clearChecked()
        ClipboardHUD.shared.show(
            "已移出队列 · 还剩 \(manager.queue.count) 条",
            detail: targets.count == 1 ? targets[0].preview : nil,
            symbol: "text.append"
        )
    }

    /// The queue tab's row button — the hover control where every other tab has a trash.
    ///
    /// One row, never the ticked set, like the other two row buttons; and the same removal
    /// ⌘⌫ and the context menu perform there, because a button that destroyed the history
    /// entry while every key beside it only took the row out of the queue would be the one
    /// irreversible thing on the tab.
    private func dequeueRow(_ index: Int) {
        guard let manager, model.results.indices.contains(index) else { return }
        model.select(index)
        let record = model.results[index]
        manager.removeFromQueue(record.id)
        ClipboardHUD.shared.show(
            "已移出队列 · 还剩 \(manager.queue.count) 条",
            detail: record.preview,
            symbol: "text.append"
        )
    }

    /// One call for the whole selection, not one per row: the store keeps a single undo
    /// buffer, and a row-at-a-time loop would commit all but the last one on the way.
    private func deleteSelected() {
        guard let manager else { return }
        let targets = model.actionTargets
        guard !targets.isEmpty else { return }
        manager.delete(targets.map(\.id))
        model.clearChecked()
    }

    /// ⌘Z. Silent when the window has passed rather than reporting a failure — by then
    /// the deletion is simply history, and there is nothing the user can do about it.
    /// Returns how many rows came back, which is also how the key decides whether it was
    /// the panel's ⌘Z at all — see `handle(_:)`.
    @discardableResult
    private func undoDelete() -> Int {
        manager?.undoDelete() ?? 0
    }

    private func togglePin() {
        guard let manager, let record = model.selected else { return }
        manager.togglePin(record.id)
    }

    // MARK: - Keyboard

    /// Arrow keys and Return have to be intercepted before the search field sees them,
    /// which a local monitor does and a SwiftUI `.onKeyPress` on a focused text field
    /// does not do reliably.
    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.isVisible else { return event }
            return self.handle(event) ? nil : event
        }
        // The window server stamps every mouse event with the modifiers held at the
        // time, which is the only account of them the panel can rely on — see
        // `modifiersHeld()`. Recorded here, before the event reaches SwiftUI, because a
        // tap gesture does not carry the event that triggered it.
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) {
            [weak self] event in
            self?.clickModifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
    }

    /// Whether an input method is in the middle of a composition right now.
    ///
    /// The field editor is an `NSTextView` behind the search field; `hasMarkedText()` is
    /// the system's own account of "there is provisional text on screen that the input
    /// method still owns". Read from the panel's first responder rather than remembered,
    /// because it changes on the keystroke *before* the one being handled.
    private var isComposing: Bool {
        guard let responder = panel?.firstResponder as? NSTextView else { return false }
        return responder.hasMarkedText()
    }

    private func keyInput(for event: NSEvent) -> ClipPanelKeyInput {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let command = flags.contains(.command)
        let queryIsEmpty = model.query.isEmpty
        let keyCode = event.keyCode
        let needsGridCheck = queryIsEmpty && (keyCode == 123 || keyCode == 124)
        return ClipPanelKeyInput(
            keyCode: keyCode,
            command: command,
            shift: flags.contains(.shift),
            option: flags.contains(.option),
            digit: command ? event.charactersIgnoringModifiers.flatMap(Int.init) : nil,
            composing: isComposing,
            queryIsEmpty: queryIsEmpty,
            selectionInGrid: needsGridCheck ? model.gridContainsSelection() : false
        )
    }

    private func handle(_ event: NSEvent) -> Bool {
        let input = keyInput(for: event)

        // Before anything else, including the first-run card: while a candidate window is
        // open the keys below belong to the input method, and a panel that dismissed its
        // introduction — or pasted a row — on the ↩ that was choosing 「粘贴」 would be
        // taking the keyboard out from under someone typing Chinese.
        guard !ClipPanelKeyRouter.belongsToInputMethod(input) else { return false }

        // The first-run card is dismissed by whatever key was pressed, and then that key
        // goes on to do its ordinary job — anything else would make an introduction into a
        // modal to be got past. Escape and `?` are the two exceptions, because both
        // already *mean* "close this": they are spent on the card and go no further.
        if model.dismissOnboarding() {
            if input.keyCode == 53 { return true }
            if input.keyCode == 44, input.shift, !input.command, !input.option { return true }
        }

        if model.handleSmartFilterDeletionKey(input.keyCode) { return true }

        switch ClipPanelKeyRouter.action(for: input) {
        case .passThrough:
            return false
        case .moveVertically(let direction, let extending):
            model.moveVertically(direction, extending: extending)
            return true
        case .move(let delta, let extending):
            model.move(by: delta, extending: extending)
            return true
        case .moveToEdge(let direction):
            model.moveToEdge(direction)
            return true
        case .pinPreview:
            model.pinPreview()
            return true
        case .unpinPreview:
            model.unpinPreview()
            return true
        case .toggleSelectAll:
            model.toggleSelectAll()
            return true
        case .undoDelete:
            // Deliberately not guarded by an empty field. The HUD promises 「⌘Z 撤销」 for
            // every deletion, and deleting a row you have just searched for is the most
            // common way to reach one — so a ⌘Z that did nothing there would be the panel
            // going back on what it had just said.
            //
            // Which is safe because the store's undo is its own test: it restores the
            // pending batch or, once the ten-second window has passed, nothing at all.
            // Nothing restored with a query in the field means the key was never ours, and
            // it falls through to the field's own text undo. With an empty field there is
            // no text to undo, so it is swallowed either way rather than beeping.
            if undoDelete() > 0 { return true }
            return input.queryIsEmpty
        case .returnKey(let option, let command):
            // The setting swaps the pair rather than taking either away: whichever ↩ is
            // not, ⌘↩ is. Under 「直接粘贴」 that makes ⌘↩ the plain-text paste it has
            // always been; under 「仅复制」 it is the paste itself.
            if option {
                enqueueSelected()
            } else if returnPastes {
                paste(plainTextOnly: command)
            } else if command {
                paste(plainTextOnly: false)
            } else {
                copySelected()
            }
            return true
        case .escape:
            if model.showingShortcuts {
                model.showingShortcuts = false
            } else if !model.query.isEmpty {
                model.query = ""
            } else if !model.checked.isEmpty {
                model.clearChecked()
            } else {
                hide()
            }
            return true
        case .cycleFilter(let backwards):
            model.cycleFilter(backwards: backwards)
            return true
        case .deleteOrDequeue:
            // On the queue tab the obvious meaning of "delete this row" is to take it
            // out of the queue, not to destroy the entry it points at.
            if model.filter == .queue { dequeueSelected() } else { deleteSelected() }
            return true
        case .toggleShortcuts:
            model.showingShortcuts.toggle()
            return true
        case .togglePin:
            togglePin()
            return true
        case .copyOnly:
            copyOnly()
            return true
        case .clearQueue:
            manager?.clearQueue()
            ClipboardHUD.shared.show("队列已清空", symbol: "trash")
            return true
        case .pasteRow(let index):
            guard model.results.indices.contains(index) else { return true }
            model.clearChecked()
            model.select(index)
            paste(plainTextOnly: false)
            return true
        }
    }
}

/// Callbacks the SwiftUI layer needs. A plain struct of closures keeps the view free
/// of any reference to AppKit plumbing.
struct ClipboardPanelActions {
    var paste: (Bool) -> Void
    var pasteKeepingOpen: () -> Void
    /// Publishes the selected clipboard representation contract without rewriting text.
    var pasteAs: (PasteAsMode) -> Void
    /// Rewrites the selected text, then publishes the result as plain text.
    var pasteTransformed: (PasteTransform) -> Void
    var copyOnly: () -> Void
    /// What ↩ does under the current setting: paste, or copy and close. For the places
    /// that mean "the default action" rather than one of the two by name.
    var returnAction: () -> Void
    var enqueue: () -> Void
    var delete: () -> Void
    /// Queue tab only: what ⌘⌫ means there — the selection leaves the dispensing order
    /// and stays in the history.
    var dequeue: () -> Void
    var togglePin: () -> Void
    var clearQueue: () -> Void
    /// Queue tab only: drop one entry out of the dispensing order, history untouched.
    var removeFromQueue: (UUID) -> Void
    /// Queue tab only: swap one entry with its neighbour. `true` moves it towards the
    /// front, which is where the next paste comes from.
    var moveInQueue: (UUID, Bool) -> Void
    var toggleShortcuts: () -> Void
    var toggleChecked: (UUID) -> Void
    /// The row's own hover buttons. Indexed rather than taking the current selection, and
    /// separate from `togglePin` / `delete` for the same reason: they act on one row,
    /// never on whatever happens to be ticked — see `act(onRow:_:)`.
    var togglePinRow: (Int) -> Void
    var deleteRow: (Int) -> Void
    /// Queue tab only: what the row's second hover button does there. The history entry
    /// is left alone, exactly as ⌘⌫ and the context menu leave it.
    var dequeueRow: (Int) -> Void
    var selectIndex: (Int) -> Void
    var activateRow: (Int) -> Void
    var hoverIndex: (Int) -> Void
    var hoverEnded: (Int) -> Void
    var edit: () -> Void
    /// A row started being dragged out. Returns what the drag carries, and arms the
    /// exemption that keeps the panel up while it is in flight.
    var dragBegan: (ClipRecord) -> NSItemProvider
    /// 收藏 tab only: put the row currently being dragged at this place in the band.
    var movePinnedRow: (Int) -> Void
    /// 收藏 tab only: move one row a single step through the band. `true` is towards the
    /// top. The context menu's half of what dragging does.
    var reorderPinned: (Int, Bool) -> Void
    /// Something was dropped onto the list from another application.
    var saveDropped: ([NSItemProvider]) -> Void
    var dismissOnboarding: () -> Void
    /// Replays the operation retained after a failed paste/copy transaction.
    var retryPaste: () -> Void
    var skipInvalidPaste: () -> Void
    var openAccessibilitySettings: () -> Void
    var dismissPasteIssue: () -> Void
    var close: () -> Void
}
