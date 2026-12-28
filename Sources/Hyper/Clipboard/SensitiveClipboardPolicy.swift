import Foundation

/// Value-semantic Codable compatibility for a Boolean introduced after existing
/// clipboard indexes had already shipped. It encodes as a plain JSON boolean and treats
/// both a missing legacy key and an explicit null as false.
@propertyWrapper
struct DefaultFalse: Codable, Equatable {
    var wrappedValue: Bool

    init(wrappedValue: Bool = false) {
        self.wrappedValue = wrappedValue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        wrappedValue = (try? container.decode(Bool.self)) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    func decode(_ type: DefaultFalse.Type, forKey key: Key) throws -> DefaultFalse {
        try decodeIfPresent(type, forKey: key) ?? DefaultFalse()
    }
}

/// A high-confidence explanation for why a clipboard entry deserves shorter retention.
/// Raw values are persisted in the encrypted clipboard index; keep them stable.
enum ClipSensitivity: String, Codable, CaseIterable, Equatable {
    case concealed
    case transient
    case oneTimeCode
    case password
    case privateKey

    var label: String {
        switch self {
        case .concealed: return "系统标记的机密内容"
        case .transient: return "系统标记的临时内容"
        case .oneTimeCode: return "一次性验证码"
        case .password: return "疑似密码（仅标记）"
        case .privateKey: return "私钥"
        }
    }

    var explanation: String {
        switch self {
        case .concealed:
            return "来源应用通过 macOS 剪贴板类型明确要求隐藏。"
        case .transient:
            return "来源应用声明这份内容只应短暂存在。"
        case .oneTimeCode:
            return "内容包含验证码语义和 4–8 位数字。"
        case .password:
            return "内容像无空格的高熵密码；启发式无法证明其一定是秘密，因此绝不自动跳过或删除。"
        case .privateKey:
            return "内容包含标准 PEM/OpenSSH 私钥边界。"
        }
    }
}

/// What Hyper does after a high-confidence sensitive classification.
enum SensitiveClipboardHandling: String, Codable, CaseIterable, Equatable {
    case skip
    case expire
    case oneTime

    var label: String {
        switch self {
        case .skip: return "不保存"
        case .expire: return "限时保存"
        case .oneTime: return "粘贴成功后删除"
        }
    }

    var explanation: String {
        switch self {
        case .skip:
            return "系统机密/临时标记、严格验证码和标准私钥不会进入历史；疑似密码只标记。"
        case .expire:
            return "可证明的敏感内容到期后永久删除，即使已经收藏；疑似密码只标记。"
        case .oneTime:
            return "可证明的敏感内容仅在完整粘贴事务成功后永久删除；失败时保留，并以到期时间兜底。疑似密码只标记。"
        }
    }
}

enum ClipboardPauseReason: Equatable {
    case manualPrivacyPause

    var label: String {
        switch self {
        case .manualPrivacyPause: return "手动隐私暂停"
        }
    }
}

struct ClipboardPauseState: Equatable {
    let reason: ClipboardPauseReason
    let resumesAt: Date
}

enum SensitiveRetentionDecision: Equatable {
    case skip
    case retain(sensitivity: ClipSensitivity, expiry: Date?, oneTime: Bool)
}

/// Pure, deterministic risk classification and retention decisions. It never logs or
/// stores the clipboard body, which keeps explanations testable without widening the
/// plaintext lifetime.
enum SensitiveClipboardPolicy {
    private static let otpKeywordExpression = try! NSRegularExpression(
        pattern: #"(?i)(?:\botp\b|\bone[- ]time(?: password| code)\b|\b(?:verification|security|login|authentication|auth) code\b|验证码|校验码|动态码|安全码|登录码)(?:\s+(?:is|为|是))?\s*[:：=\-]?\s*"#
    )

    private static let otpDigitsExpression = try! NSRegularExpression(
        pattern: #"^([0-9](?:[ -]?[0-9]){3,7})(?![ -]?[0-9])(?:\b|$)"#
    )

    private static let hostOrHostPathExpression = try! NSRegularExpression(
        pattern: #"(?i)^(?:[a-z0-9-]+\.)+[a-z]{2,63}(?::[0-9]+)?(?:[/?:#][^\s]*)?$"#
    )

    private static let assignmentExpression = try! NSRegularExpression(
        pattern: #"^[A-Za-z_][A-Za-z0-9_.-]{0,63}\s*[:=]\s*\S+$"#
    )

    private static let privateKeyHeaders = [
        "-----BEGIN PRIVATE KEY-----",
        "-----BEGIN RSA PRIVATE KEY-----",
        "-----BEGIN EC PRIVATE KEY-----",
        "-----BEGIN DSA PRIVATE KEY-----",
        "-----BEGIN OPENSSH PRIVATE KEY-----",
        "-----BEGIN PGP PRIVATE KEY BLOCK-----",
    ]
    private static let beginMarkerUpperUTF8: [UInt8] = Array("-----BEGIN ".utf8)
    private static let privateKeyHeaderUpperUTF8: [[UInt8]] = privateKeyHeaders.map {
        Array($0.utf8)
    }
    /// OTP messages are short verification texts/SMS/emails, never multi-MB code dumps or logs.
    private static let maximumOTPScanUTF8Bytes = 16 * 1024

    private static let whitespaceAndNewlineSet = CharacterSet.whitespacesAndNewlines
    private static let lowercaseSet = CharacterSet.lowercaseLetters
    private static let uppercaseSet = CharacterSet.uppercaseLetters
    private static let digitSet = CharacterSet.decimalDigits
    private static let symbolSet = CharacterSet.alphanumerics.inverted
        .subtracting(.whitespacesAndNewlines)

    private static let structuredSchemes: Set<String> = ["http", "https", "ftp", "file", "ssh"]
    private static let structuredKeywords = ["version", "build", "release"]
    private static let commandPrefixes = [
        "$ ", "sudo ", "git ", "swift ", "npm ", "pnpm ", "yarn ", "cargo ",
        "python ", "python3 ", "ruby ", "make ", "xcodebuild ",
    ]

    static func classify(offeredTypes: Set<String>, text: String?) -> ClipSensitivity? {
        if !offeredTypes.isDisjoint(with: ClipCapture.concealedTypes) { return .concealed }
        if !offeredTypes.isDisjoint(with: ClipCapture.transientTypes) { return .transient }
        guard let text else { return nil }
        let candidate = trimmedSubstring(text)
        guard !candidate.isEmpty else { return nil }

        if containsPrivateKeyHeader(in: candidate) {
            return .privateKey
        }

        if isStrictOneTimeCode(in: text, candidate: candidate) {
            return .oneTimeCode
        }

        // Deliberately high precision: ordinary tokens, UUIDs, prose and numeric values
        // must not silently acquire a destructive retention rule. Check the bounded
        // 8...128 non-whitespace 4-class shape BEFORE running URL/regex heuristics so
        // multi-MB documents and ordinary prose never pay for structured-string checks.
        guard looksLikeHighEntropyPassword(candidate) else { return nil }
        if looksLikeStructuredNonSecret(candidate) { return nil }
        return .password
    }

    private static func trimmedSubstring(_ text: String) -> Substring {
        let scalars = text.unicodeScalars
        guard let first = scalars.firstIndex(where: { !whitespaceAndNewlineSet.contains($0) }),
              let last = scalars.lastIndex(where: { !whitespaceAndNewlineSet.contains($0) })
        else {
            return text[text.endIndex..<text.endIndex]
        }
        return text[first..<scalars.index(after: last)]
    }

    @inline(__always)
    private static func asciiUpper(_ byte: UInt8) -> UInt8 {
        (byte >= 0x61 && byte <= 0x7A) ? (byte &- 32) : byte
    }

    private static func containsPrivateKeyHeader(in candidate: Substring) -> Bool {
        let utf8 = candidate.utf8
        let markerCount = beginMarkerUpperUTF8.count
        guard utf8.count >= markerCount else { return false }

        if let matched = utf8.withContiguousStorageIfAvailable({ buffer -> Bool in
            containsPrivateKeyHeader(in: buffer)
        }) {
            return matched
        }

        let marker = beginMarkerUpperUTF8
        var index = utf8.startIndex
        var remaining = utf8.count
        while remaining >= markerCount {
            if utf8[index] == 0x2D {
                var cursor = index
                var matchedMarker = true
                for expected in marker {
                    if asciiUpper(utf8[cursor]) != expected {
                        matchedMarker = false
                        break
                    }
                    cursor = utf8.index(after: cursor)
                }
                if matchedMarker {
                    for header in privateKeyHeaderUpperUTF8 where remaining >= header.count {
                        var headerCursor = cursor
                        var matchedHeader = true
                        for expected in header.dropFirst(markerCount) {
                            if asciiUpper(utf8[headerCursor]) != expected {
                                matchedHeader = false
                                break
                            }
                            headerCursor = utf8.index(after: headerCursor)
                        }
                        if matchedHeader { return true }
                    }
                }
            }
            index = utf8.index(after: index)
            remaining -= 1
        }
        return false
    }

    private static func containsPrivateKeyHeader(in buffer: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = buffer.count
        let marker = beginMarkerUpperUTF8
        let markerCount = marker.count
        guard count >= markerCount else { return false }

        let limit = count - markerCount
        var i = 0
        while i <= limit {
            if buffer[i] != 0x2D {
                i &+= 1
                continue
            }
            var j = 1
            while j < markerCount, asciiUpper(buffer[i &+ j]) == marker[j] {
                j &+= 1
            }
            if j == markerCount {
                let remaining = count - i
                for header in privateKeyHeaderUpperUTF8 where remaining >= header.count {
                    var k = markerCount
                    while k < header.count, asciiUpper(buffer[i &+ k]) == header[k] {
                        k &+= 1
                    }
                    if k == header.count { return true }
                }
            }
            i &+= 1
        }
        return false
    }

    private static func looksLikeHighEntropyPassword(_ candidate: Substring) -> Bool {
        guard candidate.utf8.count >= 8 else { return false }
        var charCount = 0
        for _ in candidate {
            charCount += 1
            if charCount > 128 { return false }
        }
        guard charCount >= 8 else { return false }

        var hasLower = false
        var hasUpper = false
        var hasDigit = false
        var hasSymbol = false
        for scalar in candidate.unicodeScalars {
            if whitespaceAndNewlineSet.contains(scalar) { return false }
            if !hasLower, lowercaseSet.contains(scalar) { hasLower = true }
            if !hasUpper, uppercaseSet.contains(scalar) { hasUpper = true }
            if !hasDigit, digitSet.contains(scalar) { hasDigit = true }
            if !hasSymbol, symbolSet.contains(scalar) { hasSymbol = true }
        }
        return hasLower && hasUpper && hasDigit && hasSymbol
    }

    private static func isStrictOneTimeCode(in text: String, candidate: Substring) -> Bool {
        guard candidate.utf8.count <= maximumOTPScanUTF8Bytes else { return false }
        let nsText = text as NSString
        let candidateRange = NSRange(candidate.startIndex..<candidate.endIndex, in: text)
        let candidateEnd = candidateRange.location + candidateRange.length
        var matched = false
        otpKeywordExpression.enumerateMatches(in: text, range: candidateRange) { match, _, stop in
            guard let match else { return }
            let upperBound = match.range.location + match.range.length
            let remaining = candidateEnd - upperBound
            guard remaining >= 4 else { return }
            let sliceLength = min(24, remaining)
            let suffix = nsText.substring(
                with: NSRange(location: upperBound, length: sliceLength)
            )
            if otpDigitsExpression.firstMatch(
                in: suffix, range: NSRange(location: 0, length: suffix.utf16.count)
            ) != nil {
                matched = true
                stop.pointee = true
            }
        }
        return matched
    }

    private static func looksLikeStructuredNonSecret(_ candidate: Substring) -> Bool {
        let value = String(candidate)
        let fullRange = NSRange(value.startIndex..<value.endIndex, in: value)
        if let url = URL(string: value),
           let scheme = url.scheme?.lowercased(),
           structuredSchemes.contains(scheme) {
            return true
        }
        if hostOrHostPathExpression.firstMatch(in: value, range: fullRange) != nil {
            return true
        }
        if assignmentExpression.firstMatch(in: value, range: fullRange) != nil {
            return true
        }

        let lower = value.lowercased()
        if lower.hasPrefix("/") || lower.hasPrefix("~/") || lower.hasPrefix("./")
            || lower.hasPrefix("../") {
            return true
        }
        if value.count >= 3 {
            let characters = Array(value.prefix(3))
            if characters[0].isLetter, characters[1] == ":",
               characters[2] == "\\" || characters[2] == "/" {
                return true
            }
        }
        if structuredKeywords.contains(where: lower.contains),
           value.rangeOfCharacter(from: digitSet) != nil {
            return true
        }
        return commandPrefixes.contains(where: lower.hasPrefix)
    }

    static func decision(
        for sensitivity: ClipSensitivity?, handling: SensitiveClipboardHandling,
        ttlMinutes: Int, now: Date
    ) -> SensitiveRetentionDecision? {
        guard let sensitivity else { return nil }
        // Password shape alone is not proof. Preserve the useful warning label while
        // making every destructive policy inapplicable to heuristic-only matches.
        if sensitivity == .password {
            return .retain(sensitivity: sensitivity, expiry: nil, oneTime: false)
        }
        switch handling {
        case .skip:
            return .skip
        case .expire, .oneTime:
            let boundedMinutes = min(max(ttlMinutes, 1), 24 * 60)
            return .retain(
                sensitivity: sensitivity,
                expiry: now.addingTimeInterval(TimeInterval(boundedMinutes * 60)),
                oneTime: handling == .oneTime
            )
        }
    }
}
