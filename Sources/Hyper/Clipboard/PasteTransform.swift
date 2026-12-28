import Foundation

/// The representation contract used by 「粘贴为…」.
///
/// These are formats, not text rewrites. `original` retains every representation that
/// passes the interoperability policy; the other cases deliberately publish a small,
/// predictable set so the receiving application cannot silently choose an unrelated
/// private flavor over the format the user asked for.
enum PasteAsMode: String, CaseIterable, Identifiable {
    case original
    case richText
    case rtf
    case html
    case plainText

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return "原始格式"
        case .richText: return "富文本"
        case .rtf: return "RTF"
        case .html: return "HTML"
        case .plainText: return "纯文本"
        }
    }
}

/// The rewrites offered by 「粘贴为…」.
///
/// Deliberately nothing but `String -> String`: no pasteboard, no record, no view. That
/// keeps the menu a list rather than a switch, and it means each rule can be exercised on
/// its own without a running panel behind it.
enum PasteTransform: String, CaseIterable, Identifiable {
    case uppercase
    case lowercase
    case titleCase
    case trimmed
    case collapseBlankLines
    case singleLine

    var id: String { rawValue }

    var label: String {
        switch self {
        case .uppercase: return "大写"
        case .lowercase: return "小写"
        case .titleCase: return "首字母大写"
        case .trimmed: return "去首尾空白"
        case .collapseBlankLines: return "合并多个空行"
        case .singleLine: return "压成单行"
        }
    }

    func apply(to text: String) -> String {
        switch self {
        case .uppercase:
            return text.localizedUppercase
        case .lowercase:
            return text.localizedLowercase
        case .titleCase:
            // Localized, so that a Turkish "i" and the like survive. It lowercases the
            // rest of each word, which is what Title Case means — an entry full of
            // acronyms is exactly the one nobody reaches for this on.
            return text.localizedCapitalized
        case .trimmed:
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .collapseBlankLines:
            // Two or more line breaks — with only blanks between them, which is what a
            // "blank" line really is — become one blank line. A single break is left
            // alone, so paragraphs keep their shape.
            return Self.collapseBlankLines(in: text)
        case .singleLine:
            return Self.collapseToSingleLine(text)
        }
    }

    private static func collapseBlankLines(in text: String) -> String {
        guard !text.isEmpty else { return "" }
        let utf8 = text.utf8
        let end = utf8.endIndex
        var output: [UInt8]?
        var copiedUpTo = utf8.startIndex
        var index = utf8.startIndex

        while index < end {
            let byte = utf8[index]
            guard byte == 0x0A || byte == 0x0D else {
                index = utf8.index(after: index)
                continue
            }

            let runStart = index
            var scan = index
            var breakCount = 0

            while scan < end {
                let current = utf8[scan]
                if current == 0x0D {
                    scan = utf8.index(after: scan)
                    if scan < end, utf8[scan] == 0x0A {
                        scan = utf8.index(after: scan)
                    }
                    breakCount += 1
                } else if current == 0x0A {
                    scan = utf8.index(after: scan)
                    breakCount += 1
                } else {
                    break
                }
                while scan < end, utf8[scan] == 0x20 || utf8[scan] == 0x09 {
                    scan = utf8.index(after: scan)
                }
            }

            if breakCount >= 2 {
                if output == nil {
                    var buffer: [UInt8] = []
                    buffer.reserveCapacity(utf8.count)
                    output = buffer
                }
                output!.append(contentsOf: utf8[copiedUpTo..<runStart])
                output!.append(0x0A)
                output!.append(0x0A)
                copiedUpTo = scan
            }
            index = scan
        }

        guard var output else { return text }
        output.append(contentsOf: utf8[copiedUpTo..<end])
        return String(decoding: output, as: UTF8.self)
    }

    private static func collapseToSingleLine(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var hasContent = false
        var pendingSpace = false
        for character in text {
            if character.isWhitespace {
                if hasContent { pendingSpace = true }
                continue
            }
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
            out.append(character)
            hasContent = true
        }
        return out
    }
}
