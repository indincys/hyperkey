import CoreGraphics

/// Virtual key codes and the modifier bookkeeping tables.
///
/// The name→keycode table follows the ANSI (US QWERTY) physical layout, which is
/// what virtual key codes describe. That means a binding of `"c"` fires on the key
/// *positioned* where `C` sits on a US keyboard — which is what muscle memory wants.
/// For anything not in the table, a config value may use the raw form `kc:8`.
enum Keys {
    /// What Caps Lock is remapped to at the HID layer, and therefore what the event
    /// tap watches for.
    ///
    /// **F19, deliberately not F18.** Anything that listens for keys ahead of our tap —
    /// an input method's shortcut listener, another remapper — sees this key on *every*
    /// press of Caps Lock, including the long holds that only mean "⌘⌃⌥⇧ is down". So
    /// it must be a key nobody would ever bind. F18 is the conventional remap target and
    /// is exactly the one people do bind (a 微信输入法 语音输入 shortcut set to F18 will
    /// fire on every Hyper hold). Leaving F18 free lets `tapAction` synthesize it on a
    /// genuine tap and nowhere else.
    static let hyperTrigger: CGKeyCode = 80

    static let command: CGKeyCode = 55
    static let shift: CGKeyCode = 56
    static let capsLock: CGKeyCode = 57
    static let option: CGKeyCode = 58
    static let control: CGKeyCode = 59
    static let function: CGKeyCode = 63
    static let escape: CGKeyCode = 53

    /// Watched so the clipboard monitor can react to a copy the instant it happens
    /// instead of waiting for its backstop poll.
    static let cKey: CGKeyCode = 8
    static let xKey: CGKeyCode = 7

    /// Every key code that produces a `flagsChanged` event, and the flag it owns.
    static let modifierFlags: [CGKeyCode: CGEventFlags] = [
        54: .maskCommand, 55: .maskCommand,
        56: .maskShift, 60: .maskShift,
        58: .maskAlternate, 61: .maskAlternate,
        59: .maskControl, 62: .maskControl,
        63: .maskSecondaryFn,
    ]

    /// Direct-switch counterpart to `modifierFlags` for the hot `flagsChanged` path:
    /// zero dictionary hashing across the 9 modifier key codes.
    @inline(__always)
    static func modifierFlag(for key: CGKeyCode) -> CGEventFlags? {
        switch key {
        case 54, 55: return .maskCommand
        case 56, 60: return .maskShift
        case 58, 61: return .maskAlternate
        case 59, 62: return .maskControl
        case 63: return .maskSecondaryFn
        default: return nil
        }
    }

    static let byName: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "return": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43,
        "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
        "delete": 51, "escape": 53, "esc": 53,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        // No Mac keyboard has these; they exist to be shortcut targets nothing else
        // uses. F19 is ours (see `hyperTrigger`), the rest are free for `tapAction`.
        "f13": 105, "f14": 107, "f15": 113, "f16": 106, "f17": 64,
        "f18": 79, "f19": 80, "f20": 90,
        "left": 123, "right": 124, "down": 125, "up": 126,
    ]

    static func code(for token: String) -> CGKeyCode? {
        let t = token.trimmingCharacters(in: .whitespaces).lowercased()
        if t.hasPrefix("kc:"), let n = UInt16(t.dropFirst(3)) { return CGKeyCode(n) }
        return byName[t]
    }

    /// Stable spelling used by profile conflict detection. Input aliases and case must
    /// collide with their canonical equivalent (`Esc` and `escape` are one key).
    static func canonicalName(for token: String) -> String? {
        guard let code = code(for: token) else { return nil }
        return name(for: code)
    }

    /// Keys Hyper cannot safely use as the second half of its own chord. F19 is the
    /// remapped Caps Lock trigger itself; modifier codes only produce `flagsChanged`, so
    /// pretending they are ordinary bindings would create a row that can never fire.
    static func systemReservationReason(for token: String) -> String? {
        guard let code = code(for: token) else { return nil }
        if code == hyperTrigger {
            return "F19 是 Hyper 的 Caps Lock 触发键，不能同时用作 Profile 快捷键。"
        }
        if modifierFlag(for: code) != nil {
            return "这个按键是系统修饰键，只产生状态事件，不能作为 Hyper 动作键。"
        }
        return nil
    }

    /// Names that are accepted on input but are never what we write back out.
    private static let aliases: Set<String> = ["esc"]

    /// Canonical name per key code. Built explicitly because `byName` holds aliases and
    /// dictionary iteration order is not defined — picking the "first" match would make
    /// the spelling we save vary between runs.
    private static let canonicalNames: [CGKeyCode: String] = {
        var table: [CGKeyCode: String] = [:]
        for (name, code) in byName where !aliases.contains(name) {
            table[code] = name
        }
        return table
    }()

    /// The config spelling for a key code. Anything without a name round-trips as a
    /// raw code, so the recorder can accept keys this table has never heard of.
    static func name(for code: CGKeyCode) -> String {
        canonicalNames[code] ?? "kc:\(code)"
    }

    /// How a key is shown in the UI — the symbols people expect on a Mac.
    static let displayNames: [String: String] = [
        "space": "Space", "return": "↩", "tab": "⇥", "delete": "⌫", "escape": "⎋",
        "up": "↑", "down": "↓", "left": "←", "right": "→",
    ]

    static func display(for code: CGKeyCode) -> String {
        let key = name(for: code)
        if let pretty = displayNames[key] { return pretty }
        return key.count == 1 ? key.uppercased() : key
    }

    static func display(forName name: String) -> String {
        if let pretty = displayNames[name] { return pretty }
        return name.count == 1 ? name.uppercased() : name
    }
}
