import Foundation

struct ClipQueryTerm: Codable, Equatable, Sendable {
    var value: String
    var negated: Bool
    var phrase: Bool
}

struct ClipQuery: Equatable, Sendable {
    var textTerms: [ClipQueryTerm] = []
    var appTerms: [ClipQueryTerm] = []
    var kinds: Set<ClipKind> = []
    var excludedKinds: Set<ClipKind> = []
    var before: Date?
    var after: Date?
    var pinned: Bool?
    var queued: Bool?

    var highlightTerms: [String] {
        textTerms.filter { !$0.negated }.map(\.value)
    }

    var hasPositiveTextTerm: Bool { textTerms.contains { !$0.negated } }

    var isEmpty: Bool {
        textTerms.isEmpty && appTerms.isEmpty && kinds.isEmpty
            && excludedKinds.isEmpty && before == nil && after == nil
            && pinned == nil && queued == nil
    }
}

struct ClipQueryParseError: Error, Equatable, LocalizedError, Sendable {
    var position: Int
    var message: String

    var errorDescription: String? { "位置 \(position + 1)：\(message)" }
}

enum ClipQueryParser {
    private struct Token {
        var value: String
        var negated: Bool
        var phrase: Bool
        var position: Int
    }

    static func parse(_ source: String) throws -> ClipQuery {
        var query = ClipQuery()
        for token in try tokenize(source) {
            // A complete URL contains a colon but is search text, not an unknown field.
            // Quoting and escaping are already resolved by the tokenizer at this point.
            if token.value.range(of: "://") != nil {
                let value = normalized(token.value)
                query.textTerms.append(ClipQueryTerm(
                    value: value, negated: token.negated, phrase: token.phrase
                ))
                continue
            }
            let split = token.value.firstIndex(of: ":")
            guard let split else {
                let value = normalized(token.value)
                guard !value.isEmpty else { continue }
                query.textTerms.append(ClipQueryTerm(
                    value: value, negated: token.negated, phrase: token.phrase
                ))
                continue
            }

            let field = token.value[..<split].lowercased()
            let rawValue = String(token.value[token.value.index(after: split)...])
            guard !rawValue.isEmpty else {
                throw issue(token, "筛选字段缺少值")
            }
            switch field {
            case "app":
                query.appTerms.append(ClipQueryTerm(
                    value: normalized(rawValue), negated: token.negated, phrase: token.phrase
                ))
            case "type":
                guard let kind = kind(from: rawValue) else {
                    throw issue(token, "未知类型“\(rawValue)”")
                }
                if token.negated { query.excludedKinds.insert(kind) }
                else {
                    if let existing = query.kinds.first, existing != kind {
                        throw issue(token, "type 只能指定一个互不冲突的类型")
                    }
                    query.kinds.insert(kind)
                }
            case "before":
                guard !token.negated else { throw issue(token, "日期筛选不支持否定") }
                let value = try date(from: rawValue, token: token, endOfDay: false)
                query.before = query.before.map { min($0, value) } ?? value
            case "after":
                guard !token.negated else { throw issue(token, "日期筛选不支持否定") }
                let value = try date(from: rawValue, token: token, endOfDay: false)
                query.after = query.after.map { max($0, value) } ?? value
            case "is":
                switch rawValue.lowercased() {
                case "pinned", "pin", "收藏":
                    let value = !token.negated
                    if let existing = query.pinned, existing != value {
                        throw issue(token, "is:pinned 条件相互矛盾")
                    }
                    query.pinned = value
                case "queued", "queue", "队列":
                    let value = !token.negated
                    if let existing = query.queued, existing != value {
                        throw issue(token, "is:queued 条件相互矛盾")
                    }
                    query.queued = value
                default: throw issue(token, "未知状态“\(rawValue)”")
                }
            default:
                throw issue(token, "未知筛选字段“\(field)”")
            }
        }
        if let after = query.after, let before = query.before, after >= before {
            throw ClipQueryParseError(position: 0, message: "after 必须早于 before")
        }
        if !query.kinds.isDisjoint(with: query.excludedKinds) {
            throw ClipQueryParseError(position: 0, message: "同一类型不能同时包含和排除")
        }
        return query
    }

    private static func tokenize(_ source: String) throws -> [Token] {
        let characters = Array(source)
        var result: [Token] = []
        var index = 0
        while index < characters.count {
            while index < characters.count, characters[index].isWhitespace { index += 1 }
            guard index < characters.count else { break }
            let start = index
            var negated = false
            if characters[index] == "-" {
                negated = true
                index += 1
                guard index < characters.count, !characters[index].isWhitespace else {
                    throw ClipQueryParseError(position: start, message: "否定符后缺少条件")
                }
            }

            var buffer = ""
            var phrase = false
            var quoted = false
            var escaped = false
            while index < characters.count {
                let character = characters[index]
                if escaped {
                    buffer.append(character)
                    escaped = false
                    index += 1
                    continue
                }
                if character == "\\" {
                    escaped = true
                    index += 1
                    continue
                }
                if character == "\"" {
                    quoted.toggle()
                    phrase = true
                    index += 1
                    continue
                }
                if character.isWhitespace, !quoted { break }
                buffer.append(character)
                index += 1
            }
            if escaped {
                throw ClipQueryParseError(position: index - 1, message: "转义符后缺少字符")
            }
            if quoted {
                let quote = characters[start...].firstIndex(of: "\"") ?? start
                throw ClipQueryParseError(position: quote, message: "引号未闭合")
            }
            guard !buffer.isEmpty else {
                throw ClipQueryParseError(position: start, message: "空条件无效")
            }
            result.append(Token(
                value: buffer, negated: negated, phrase: phrase, position: start
            ))
        }
        return result
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    private static func normalized(_ value: String) -> String {
        var needsSlowPath = false
        let fastResult = value.utf8.withContiguousStorageIfAvailable { bytes -> String? in
            for byte in bytes where byte >= 0x80 {
                needsSlowPath = true
                return nil
            }
            var start = 0
            var end = bytes.count
            while start < end, isASCIIWhitespace(bytes[start]) { start += 1 }
            while end > start, isASCIIWhitespace(bytes[end - 1]) { end -= 1 }
            guard start < end else { return "" }
            var hasUppercase = false
            for idx in start..<end {
                let b = bytes[idx]
                if b >= 65 && b <= 90 { hasUppercase = true; break }
            }
            if !hasUppercase && start == 0 && end == bytes.count { return value }
            var out = [UInt8](repeating: 0, count: end - start)
            for idx in start..<end {
                let b = bytes[idx]
                out[idx - start] = (b >= 65 && b <= 90) ? b + 32 : b
            }
            return String(decoding: out, as: UTF8.self)
        }
        if !needsSlowPath, let result = fastResult ?? nil { return result }
        if !needsSlowPath, fastResult == nil {
            var allASCII = true
            for byte in value.utf8 where byte >= 0x80 {
                allASCII = false
                break
            }
            if allASCII {
                let bytes = Array(value.utf8)
                var start = 0
                var end = bytes.count
                while start < end, isASCIIWhitespace(bytes[start]) { start += 1 }
                while end > start, isASCIIWhitespace(bytes[end - 1]) { end -= 1 }
                guard start < end else { return "" }
                var out = [UInt8](repeating: 0, count: end - start)
                for idx in start..<end {
                    let b = bytes[idx]
                    out[idx - start] = (b >= 65 && b <= 90) ? b + 32 : b
                }
                return String(decoding: out, as: UTF8.self)
            }
        }
        return value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func kind(from raw: String) -> ClipKind? {
        kindByAlias[normalized(raw)]
    }

    private static let aliases: [ClipKind: Set<String>] = [
        .text: ["plain", "plaintext", "文本"],
        .richText: ["rich", "rtf", "html", "富文本"],
        .url: ["link", "链接", "网址"],
        .image: ["photo", "picture", "图片", "图像"],
        .files: ["file", "folder", "文件", "文件夹"],
        .color: ["colour", "颜色"],
    ]

    private static let kindByAlias: [String: ClipKind] = {
        var map: [String: ClipKind] = [:]
        for kind in ClipKind.allCases {
            map[kind.rawValue.lowercased()] = kind
            map[kind.label.lowercased()] = kind
            for alias in aliases[kind, default: []] {
                map[alias] = kind
            }
        }
        return map
    }()

    private static let dateFormatterLock = NSLock()
    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    private static let ymdFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        return formatter
    }()

    /// Pure-Swift UTC Gregorian parser for the overwhelmingly common `YYYY-MM-DD` form
    /// (years 1583...9999 where proleptic Gregorian matches `Calendar(.gregorian)`).
    /// Avoids Foundation formatter allocation and lock contention completely.
    private static func parseFastYMD(_ raw: String) -> Date? {
        guard raw.utf8.count == 10 else { return nil }
        func parseBytes<B: RandomAccessCollection>(_ bytes: B) -> (year: Int, month: Int, day: Int)?
            where B.Element == UInt8, B.Index == Int
        {
            guard bytes[4] == 0x2D, bytes[7] == 0x2D else { return nil }
            func digit(_ index: Int) -> Int? {
                let b = bytes[index]
                guard b >= 0x30 && b <= 0x39 else { return nil }
                return Int(b - 0x30)
            }
            guard let y0 = digit(0), let y1 = digit(1), let y2 = digit(2), let y3 = digit(3),
                  let m0 = digit(5), let m1 = digit(6),
                  let d0 = digit(8), let d1 = digit(9)
            else { return nil }
            return (y0 * 1000 + y1 * 100 + y2 * 10 + y3, m0 * 10 + m1, d0 * 10 + d1)
        }
        let parsed: (year: Int, month: Int, day: Int)? =
            raw.utf8.withContiguousStorageIfAvailable { parseBytes($0) }
            ?? parseBytes(Array(raw.utf8))
        guard let (year, month, day) = parsed,
              year >= 1583, (1...12).contains(month), day >= 1
        else { return nil }
        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int
        switch month {
        case 2: maxDay = isLeap ? 29 : 28
        case 4, 6, 9, 11: maxDay = 30
        default: maxDay = 31
        }
        guard day <= maxDay else { return nil }
        // Howard Hinnant's civil-from-days inverse: exact days since 1970-01-01 UTC.
        let y = month <= 2 ? year - 1 : year
        let era = y / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        return Date(timeIntervalSince1970: TimeInterval(days) * 86_400)
    }

    private static func date(from raw: String, token: Token, endOfDay: Bool) throws -> Date {
        if let fast = parseFastYMD(raw) {
            return endOfDay ? fast.addingTimeInterval(86_400) : fast
        }
        let resolved: Date? = dateFormatterLock.withLock {
            if let date = isoFractionalFormatter.date(from: raw) { return date }
            if let date = isoFormatter.date(from: raw) { return date }
            if let date = ymdFormatter.date(from: raw), ymdFormatter.string(from: date) == raw {
                return endOfDay ? date.addingTimeInterval(86_400) : date
            }
            return nil
        }
        guard let resolved else {
            throw issue(token, "日期必须是 YYYY-MM-DD 或 ISO-8601")
        }
        return resolved
    }

    private static func issue(_ token: Token, _ message: String) -> ClipQueryParseError {
        ClipQueryParseError(position: token.position, message: message)
    }
}
