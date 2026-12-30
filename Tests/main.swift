// ══════════════════════════════════════════════════════════════════
//  Tests/main.swift — SalukaKey core unit & integration test suite
// ══════════════════════════════════════════════════════════════════

import Foundation

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Minimal test harness
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

private var totalTests = 0
private var failedTests = 0
private var currentSuite = ""

private func suite(_ name: String, _ body: () -> Void) {
    currentSuite = name
    print("\n== \(name) ==")
    body()
}

private func check(
    _ condition: @autoclosure () -> Bool,
    _ message: String,
    file: String = #file,
    line: Int = #line
) {
    totalTests += 1
    if condition() {
        print("  [PASS] \(message)")
    } else {
        failedTests += 1
        print("  [FAIL] \(currentSuite): \(message) (\(URL(fileURLWithPath: file).lastPathComponent):\(line))")
    }
}

private func checkEqual<T: Equatable>(
    _ actual: T,
    _ expected: T,
    _ message: String,
    file: String = #file,
    line: Int = #line
) {
    totalTests += 1
    if actual == expected {
        print("  [PASS] \(message)")
    } else {
        failedTests += 1
        print("  [FAIL] \(currentSuite): \(message) — expected \(String(reflecting: expected)), got \(String(reflecting: actual)) (\(URL(fileURLWithPath: file).lastPathComponent):\(line))")
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Test layouts (US QWERTY + Russian PC + Russian Mac)
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

private let kEN = "com.apple.keylayout.US"
private let kRU = "com.apple.keylayout.RussianWin"
private let kRUMac = "com.apple.keylayout.Russian"

private func makeMaps(macRussian: Bool = false) -> (en: InputSourceManager.CharacterMap, ru: InputSourceManager.CharacterMap) {
    let enUnshifted: [UInt16: Character] = [
        0x00: "a", 0x01: "s", 0x02: "d", 0x03: "f", 0x04: "h", 0x05: "g",
        0x06: "z", 0x07: "x", 0x08: "c", 0x09: "v", 0x0B: "b",
        0x0C: "q", 0x0D: "w", 0x0E: "e", 0x0F: "r", 0x10: "y", 0x11: "t",
        0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x16: "6", 0x17: "5",
        0x18: "=", 0x19: "9", 0x1A: "7", 0x1B: "-", 0x1C: "8", 0x1D: "0",
        0x1E: "]", 0x1F: "o", 0x20: "u", 0x21: "[", 0x22: "i", 0x23: "p",
        0x25: "l", 0x26: "j", 0x27: "'", 0x28: "k", 0x29: ";", 0x2A: "\\",
        0x2B: ",", 0x2C: "/", 0x2D: "n", 0x2E: "m", 0x2F: ".",
        0x31: " ", 0x32: "`",
    ]
    let enShifted: [UInt16: Character] = [
        0x00: "A", 0x01: "S", 0x02: "D", 0x03: "F", 0x04: "H", 0x05: "G",
        0x06: "Z", 0x07: "X", 0x08: "C", 0x09: "V", 0x0B: "B",
        0x0C: "Q", 0x0D: "W", 0x0E: "E", 0x0F: "R", 0x10: "Y", 0x11: "T",
        0x12: "!", 0x13: "@", 0x14: "#", 0x15: "$", 0x16: "^", 0x17: "%",
        0x18: "+", 0x19: "(", 0x1A: "&", 0x1B: "_", 0x1C: "*", 0x1D: ")",
        0x1E: "}", 0x1F: "O", 0x20: "U", 0x21: "{", 0x22: "I", 0x23: "P",
        0x25: "L", 0x26: "J", 0x27: "\"", 0x28: "K", 0x29: ":", 0x2A: "|",
        0x2B: "<", 0x2C: "?", 0x2D: "N", 0x2E: "M", 0x2F: ">",
        0x31: " ", 0x32: "~",
    ]

    var ruUnshifted: [UInt16: Character] = [
        0x00: "ф", 0x01: "ы", 0x02: "в", 0x03: "а", 0x04: "р", 0x05: "п",
        0x06: "я", 0x07: "ч", 0x08: "с", 0x09: "м", 0x0B: "и",
        0x0C: "й", 0x0D: "ц", 0x0E: "у", 0x0F: "к", 0x10: "н", 0x11: "е",
        0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x16: "6", 0x17: "5",
        0x18: "=", 0x19: "9", 0x1A: "7", 0x1B: "-", 0x1C: "8", 0x1D: "0",
        0x1E: "ъ", 0x1F: "щ", 0x20: "г", 0x21: "х", 0x22: "ш", 0x23: "з",
        0x25: "д", 0x26: "о", 0x27: "э", 0x28: "л", 0x29: "ж", 0x2A: "\\",
        0x2B: "б", 0x2C: ".", 0x2D: "т", 0x2E: "ь", 0x2F: "ю",
        0x31: " ", 0x32: "ё",
    ]
    var ruShifted: [UInt16: Character] = [
        0x00: "Ф", 0x01: "Ы", 0x02: "В", 0x03: "А", 0x04: "Р", 0x05: "П",
        0x06: "Я", 0x07: "Ч", 0x08: "С", 0x09: "М", 0x0B: "И",
        0x0C: "Й", 0x0D: "Ц", 0x0E: "У", 0x0F: "К", 0x10: "Н", 0x11: "Е",
        0x12: "!", 0x13: "\"", 0x14: "№", 0x15: ";", 0x16: ":", 0x17: "%",
        0x18: "+", 0x19: "(", 0x1A: "?", 0x1B: "_", 0x1C: "*", 0x1D: ")",
        0x1E: "Ъ", 0x1F: "Щ", 0x20: "Г", 0x21: "Х", 0x22: "Ш", 0x23: "З",
        0x25: "Д", 0x26: "О", 0x27: "Э", 0x28: "Л", 0x29: "Ж", 0x2A: "/",
        0x2B: "Б", 0x2C: ",", 0x2D: "Т", 0x2E: "Ь", 0x2F: "Ю",
        0x31: " ", 0x32: "Ё",
    ]
    if macRussian {
        ruUnshifted[0x32] = "]"
        ruShifted[0x32] = "["
        ruUnshifted[0x2A] = "ё"
        ruShifted[0x2A] = "Ё"
        ruUnshifted[0x2C] = "/"
        ruShifted[0x2C] = "?"
    }

    return (
        InputSourceManager.CharacterMap(unshifted: enUnshifted,
                                        shifted: enShifted,
                                        script: .latin),
        InputSourceManager.CharacterMap(unshifted: ruUnshifted,
                                        shifted: ruShifted,
                                        script: .cyrillic)
    )
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Mock spell checker
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

private final class MockSpellChecker: SpellChecking {
    var enWords: Set<String>
    var ruWords: Set<String>

    init(includeLaughInRu: Bool = false) {
        enWords = [
            "ff", "fff", "he", "hello", "don't", "it's", "i'm",
            "test", "this", "the", "and", "let", "be", "if",
            "github", "fps", "foo", "bar", "obj", "fn", "arr",
            "email", "mail", "index", "world", "hi", "ok", "go",
            "in", "to", "we", "key", "list", "map", "result", "array"
        ]
        ruWords = [
            "лоб", "топь", "ты", "друзья", "привет", "тебя", "большой",
            "люблю", "нож", "мох", "алоэ", "объект", "ёж", "хэш",
            "дома", "школе", "тобой", "тебе", "мамы", "дом", "мы",
            "иду", "был", "думаю", "я", "и", "в", "с", "к", "у", "о",
            "ебака", "тест",
            "воздух", "дождь", "любовь", "съезд", "хор", "схема",
            "жук", "это", "мэр", "бар", "юг", "полю", "даёт", "моё"
        ]
        if includeLaughInRu {
            ruWords.insert("хаха")
            ruWords.insert("ахаха")
        }
    }

    func isValidWord(_ word: String, language: String) -> Bool {
        let lower = word.lowercased()
        switch language {
        case "en": return enWords.contains(lower)
        case "ru": return ruWords.contains(lower)
        default:   return false
        }
    }

    func hasCompletions(_ prefix: String, language: String) -> Bool {
        let lower = prefix.lowercased()
        let dict = language == "en" ? enWords : ruWords
        return dict.contains { $0.hasPrefix(lower) && $0.count > lower.count }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Test harness: SimulatedDocument
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

private final class SimulatedDocument {
    let mgr: InputSourceManager
    let defaults: UserDefaults
    let suiteName: String
    let store: WordExceptionStore
    let engine: TypingEngine
    var text: [Character] = []
    var cursor: Int = 0
    var currentID: String
    /// When true, `selectLayout` succeeds without updating `currentID`
    /// immediately — simulating macOS async TISSelectInputSource lag.
    var simulateAsyncSwitchLag: Bool = false
    private(set) var pendingTargetID: String?

    init(startID: String = kEN,
         includeLaughInRu: Bool = false,
         macRussian: Bool = false,
         simulateAsyncSwitchLag: Bool = false) {
        let maps = makeMaps(macRussian: macRussian)
        let ruID = macRussian ? kRUMac : kRU
        self.mgr = InputSourceManager(
            customMaps: [(kEN, maps.en), (ruID, maps.ru)],
            currentID: startID
        )
        self.currentID = startID
        self.simulateAsyncSwitchLag = simulateAsyncSwitchLag
        self.suiteName = "SalukaKeyTests.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        ud.removePersistentDomain(forName: suiteName)
        self.defaults = ud
        self.store = WordExceptionStore(defaults: ud)
        self.engine = TypingEngine(inputManager: mgr, exceptions: store)
        self.engine.selectLayout = { [weak self] targetID in
            guard let self = self else { return false }
            if self.simulateAsyncSwitchLag {
                guard self.mgr.maps[targetID] != nil else { return false }
                self.pendingTargetID = targetID
                return true
            }
            let ok = self.mgr.selectByID(targetID)
            if ok { self.currentID = targetID }
            return ok
        }
        LanguageHeuristics.spellChecker = MockSpellChecker(
            includeLaughInRu: includeLaughInRu
        )
    }

    func flushPendingLayoutSwitch() {
        if let target = pendingTargetID {
            _ = mgr.selectByID(target)
            currentID = target
            pendingTargetID = nil
        }
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }

    var content: String { String(text) }

    func setLayout(_ id: String) {
        _ = mgr.selectByID(id)
        currentID = id
    }

    func singleShift() {
        let prev = currentID
        mgr.cycleToNext()
        currentID = mgr.currentSourceID() ?? prev
        engine.noteSingleShift(from: prev, to: currentID)
    }

    func typeString(_ s: String) {
        let physicalLayout = currentID
        for ch in s {
            typeChar(ch, physicalLayout: physicalLayout)
        }
    }

    func typeChar(_ ch: Character, physicalLayout: String? = nil) {
        let lookupLayout = physicalLayout ?? currentID
        guard let lookupMap = mgr.maps[lookupLayout],
              let activeMap = mgr.maps[currentID] else {
            fatalError("No map for \(lookupLayout) or \(currentID)")
        }
        let keyCode: UInt16
        let shifted: Bool
        if let kc = lookupMap.reverseUnshifted[ch] {
            keyCode = kc
            shifted = false
        } else if let kc = lookupMap.reverseShifted[ch] {
            keyCode = kc
            shifted = true
        } else {
            fatalError("Character \(String(reflecting: ch)) not in layout \(lookupLayout)")
        }
        let emitted: Character
        if lookupLayout == currentID {
            emitted = ch
        } else if let mapped = shifted ? activeMap.shifted[keyCode] : activeMap.unshifted[keyCode] {
            emitted = mapped
        } else {
            emitted = ch
        }
        let upper = emitted.isLetter ? emitted.isUppercase : shifted
        let action = engine.handleKey(
            keyCode: keyCode,
            character: emitted,
            shifted: shifted,
            uppercase: upper,
            currentSourceID: currentID
        )
        switch action {
        case .passThrough:
            text.insert(emitted, at: cursor)
            cursor += 1
        case .replace(let deleteCount, let insertText, _):
            let removeStart = max(0, cursor - deleteCount)
            text.removeSubrange(removeStart..<cursor)
            cursor = removeStart
            let inserted = Array(insertText)
            text.insert(contentsOf: inserted, at: cursor)
            cursor += inserted.count
        }
    }

    func doubleShift() {
        // Mimic real behavior: first Shift cycles layout, second triggers conversion.
        let fallback = currentID
        singleShift()
        guard let result = engine.doubleShiftLastToken(
            fallbackSourceID: fallback
        ) else {
            if let rec = engine.lastSwitch {
                setLayout(rec.previousSourceID)
                engine.lastSwitch = nil
            }
            return
        }
        setLayout(result.dstID)
        let targetPos = max(0, cursor - result.trailingSpaces)
        let removeStart = max(0, targetPos - result.deleteCount)
        text.removeSubrange(removeStart..<targetPos)
        let inserted = Array(result.insertText)
        text.insert(contentsOf: inserted, at: removeStart)
        cursor = removeStart + inserted.count + result.trailingSpaces
    }
}

private func makeIsolatedDefaults() -> (UserDefaults, String) {
    let name = "SalukaKeyTests.\(UUID().uuidString)"
    let ud = UserDefaults(suiteName: name)!
    ud.removePersistentDomain(forName: name)
    return (ud, name)
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Group 1: Bug 1 — Manual conversion & punctuation pairs
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

suite("Bug 1 — Manual conversion & bidirectional punctuation pairs") {
    let maps = makeMaps(macRussian: false)
    let mgr = InputSourceManager(customMaps: [(kEN, maps.en), (kRU, maps.ru)], currentID: kEN)
    LanguageHeuristics.spellChecker = MockSpellChecker(includeLaughInRu: false)

    // Required pairs (text-based convertText)
    checkEqual(mgr.convertText("kj,", from: kEN, to: kRU), "лоб", "EN→RU kj, → лоб")
    checkEqual(mgr.convertText("лоб", from: kRU, to: kEN), "kj,", "RU→EN лоб → kj,")
    checkEqual(mgr.convertText("[f[f", from: kEN, to: kRU), "хаха", "EN→RU [f[f → хаха (even with 'ff' valid in EN)")
    checkEqual(mgr.convertText("хаха", from: kRU, to: kEN), "[f[f", "RU→EN хаха → [f[f")
    checkEqual(mgr.convertText("f[f[f", from: kEN, to: kRU), "ахаха", "EN→RU f[f[f → ахаха (even with 'fff' valid in EN)")
    checkEqual(mgr.convertText("ахаха", from: kRU, to: kEN), "f[f[f", "RU→EN ахаха → f[f[f")

    // All 7 punctuation-letter pairs + Shift variants
    let pairs: [(String, String)] = [
        ("[", "х"), ("{", "Х"),
        ("]", "ъ"), ("}", "Ъ"),
        (";", "ж"), (":", "Ж"),
        ("'", "э"), ("\"", "Э"),
        (",", "б"), ("<", "Б"),
        (".", "ю"), (">", "Ю"),
        ("`", "ё"), ("~", "Ё"),
    ]
    for (en, ru) in pairs {
        checkEqual(mgr.convertText(en, from: kEN, to: kRU), ru, "EN→RU \(en) → \(ru)")
        checkEqual(mgr.convertText(ru, from: kRU, to: kEN), en, "RU→EN \(ru) → \(en)")
    }

    // Apple Mac Russian map still converts ` ↔ ё via explicit bidirectional table
    let macMaps = makeMaps(macRussian: true)
    let macMgr = InputSourceManager(customMaps: [(kEN, macMaps.en), (kRUMac, macMaps.ru)], currentID: kEN)
    checkEqual(macMgr.convertText("`;", from: kEN, to: kRUMac), "ёж", "Mac Russian EN→RU `; → ёж")
    checkEqual(macMgr.convertText("ёж", from: kRUMac, to: kEN), "`;", "Mac Russian RU→EN ёж → `;")

    // Multi-punctuation-letter words
    let wordPairs: [(String, String)] = [
        ("k.,k.", "люблю"),
        ("j,]trn", "объект"),
        ("yj;", "нож"),
        ("vj[", "мох"),
        ("fkj'", "алоэ"),
        ("`;", "ёж"),
        ("['i", "хэш"),
        ("<jkmijq", "Большой"),
    ]
    for (en, ru) in wordPairs {
        checkEqual(mgr.convertText(en, from: kEN, to: kRU), ru, "EN→RU \(en) → \(ru)")
        checkEqual(mgr.convertText(ru, from: kRU, to: kEN), en, "RU→EN \(ru) → \(en)")
    }

    // Simulated typing: "топь, " (RU) + "kj," (EN) + Double-Shift → "топь, лоб"
    let doc1 = SimulatedDocument(startID: kRU)
    doc1.engine.autoSwitchEnabled = false
    doc1.typeString("топь, ")
    doc1.singleShift()
    doc1.typeString("kj,")
    doc1.doubleShift()
    checkEqual(doc1.content, "топь, лоб", "Manual Double-Shift converts топь, kj, → топь, лоб (not ло,)")

    // Repeated Double-Shift toggle round-trips preserving physical keycodes
    let doc2 = SimulatedDocument(startID: kEN)
    doc2.engine.autoSwitchEnabled = false
    doc2.typeString("kj,")
    doc2.doubleShift()
    checkEqual(doc2.content, "лоб", "Round-trip 1: kj, → лоб")
    doc2.doubleShift()
    checkEqual(doc2.content, "kj,", "Round-trip 2: лоб → kj,")

    let doc3 = SimulatedDocument(startID: kEN)
    doc3.engine.autoSwitchEnabled = false
    doc3.typeString("[f[f")
    doc3.doubleShift()
    checkEqual(doc3.content, "хаха", "Round-trip 1: [f[f → хаха")
    doc3.doubleShift()
    checkEqual(doc3.content, "[f[f", "Round-trip 2: хаха → [f[f")

    let doc4 = SimulatedDocument(startID: kEN)
    doc4.engine.autoSwitchEnabled = false
    doc4.typeString("f[f[f")
    doc4.doubleShift()
    checkEqual(doc4.content, "ахаха", "Round-trip 1: f[f[f → ахаха")
    doc4.doubleShift()
    checkEqual(doc4.content, "f[f[f", "Round-trip 2: ахаха → f[f[f")

    // Unconditional manual conversion: never consults dictionary or preserves trailing punctuation
    let unconditionalCases: [(String, String)] = [
        ("hello,", "руддщб"),
        ("fr,", "акб"),
        ("FR<", "АКБ"),
        ("djple[", "воздух"),
        ("DJPLE{", "ВОЗДУХ"),
        ("lj;lm", "дождь"),
        ("LJ:LM", "ДОЖДЬ"),
        ("KJ<", "ЛОБ"),
        ("k.,jdm", "любовь"),
        ("K><JDM", "ЛЮБОВЬ"),
        ("K.>JDM", "ЛюЮОВЬ"),
        (";r[", "жкх"),
        (":R{", "ЖКХ"),
        ("[p", "хз"),
        ("{P", "ХЗ"),
        ("]f", "ъа"),
        ("}F", "ЪА"),
        ("f]", "аъ"),
        ("F}", "АЪ"),
    ]
    for (en, ru) in unconditionalCases {
        let d = SimulatedDocument(startID: kEN)
        d.engine.autoSwitchEnabled = false
        d.typeString(en)
        d.doubleShift()
        checkEqual(d.content, ru, "Manual Double-Shift unconditional EN→RU \(en) → \(ru)")
        d.doubleShift()
        checkEqual(d.content, en, "Manual Double-Shift round-trip RU→EN \(ru) → \(en)")
    }

    // Real Russian comma (0x2C + Shift on PC Russian) ends the word instead of sticking as letter б
    let ruCommaDoc = SimulatedDocument(startID: kRU)
    ruCommaDoc.typeString("топь")
    let commaAction = ruCommaDoc.engine.handleKey(
        keyCode: 0x2C, character: ",", shifted: true, uppercase: false, currentSourceID: kRU
    )
    checkEqual(commaAction, .passThrough, "Real Russian comma (0x2C+Shift) passes through")
    check(ruCommaDoc.engine.wordBuffer.isEmpty, "Real Russian comma ends wordBuffer")
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Group 2: Bug 1 — Tokenization & auto-switch
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

suite("Bug 1 — Tokenization & Auto-switch while typing") {
    // kj, in EN → auto-switches to лоб
    let doc1 = SimulatedDocument(startID: kEN, includeLaughInRu: false)
    doc1.typeString("kj,")
    checkEqual(doc1.content, "лоб", "Auto-switch kj, → лоб")
    checkEqual(doc1.currentID, kRU, "Layout switched to RU after kj,")

    // [f[f in EN (хаха NOT in RU dict, 'ff' IS in EN dict) → auto-switches to хаха
    let doc2 = SimulatedDocument(startID: kEN, includeLaughInRu: false)
    doc2.typeString("[f[f")
    checkEqual(doc2.content, "хаха", "Auto-switch [f[f → хаха (non-dictionary fallback)")
    checkEqual(doc2.currentID, kRU, "Layout switched to RU after [f[f")

    // f[f[f in EN (ахаха NOT in RU dict, 'fff' IS in EN dict) → auto-switches to ахаха
    let doc3 = SimulatedDocument(startID: kEN, includeLaughInRu: false)
    doc3.typeString("f[f[f")
    checkEqual(doc3.content, "ахаха", "Auto-switch f[f[f → ахаха (non-dictionary fallback)")
    checkEqual(doc3.currentID, kRU, "Layout switched to RU after f[f[f")

    // Same when хаха/ахаха ARE in RU dictionary (spell-check fast path)
    let doc2d = SimulatedDocument(startID: kEN, includeLaughInRu: true)
    doc2d.typeString("[f[f")
    checkEqual(doc2d.content, "хаха", "Auto-switch [f[f → хаха (dictionary path)")

    let doc3d = SimulatedDocument(startID: kEN, includeLaughInRu: true)
    doc3d.typeString("f[f[f")
    checkEqual(doc3d.content, "ахаха", "Auto-switch f[f[f → ахаха (dictionary path)")

    // Two consecutive leading punctuation-letters don't wipe buffer
    let doc4 = SimulatedDocument(startID: kEN)
    doc4.typeString("['i ")
    checkEqual(doc4.content, "хэш ", "Two leading punctuation-letters: ['i → хэш ")

    // `; + space → ёж
    let doc5 = SimulatedDocument(startID: kEN)
    doc5.typeString("`; ")
    checkEqual(doc5.content, "ёж ", "Boundary punctuation-letter word: `; → ёж ")

    // Negative cases: must NOT falsely auto-switch
    for sample in [
        "hello, ", "he, ", "ok, ", "go, ", "hi, ", "in, ", "to, ", "we, ",
        "don't ", "\"hi\" ", "'x' ", ".... ",
        "a < b ", "5<10 ", "a<b ", "List<T> ", "Vec<u8> ",
        "arr[i] ", "arr[0] ", "a[i] ",
        "foo.bar ", "obj.fn ", "b2 ",
        "d, ", "a, ", "x: ", "cfg: ", "cfg; ", "cmd: ", "tls: ", "err: ", "str, ", "ptr, ", "btn, "
    ] {
        let neg = SimulatedDocument(startID: kEN)
        neg.typeString(sample)
        checkEqual(neg.content, sample, "Negative case stays unchanged: \(String(reflecting: sample))")
        checkEqual(neg.currentID, kEN, "Negative case keeps EN layout: \(String(reflecting: sample))")
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Group 2b: Full 14-symbol matrix (start/middle/end, lower/upper)
//                 + abbreviations + async TIS switch lag
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

suite("Bug 1 (extended) — Full 14-symbol matrix, abbreviations & async lag") {
    // 1. Dictionary words covering all 14 symbols at start, middle, end (lower + upper)
    let autoDictMatrix: [(String, String, String)] = [
        ("[jh ", "хор ", "[ start lower"),
        ("{JH ", "ХОР ", "{ start upper"),
        ("c[tvf ", "схема ", "[ middle lower"),
        ("C{TVF ", "СХЕМА ", "{ middle upper"),
        ("djple[ ", "воздух ", "[ end lower"),
        ("DJPLE{ ", "ВОЗДУХ ", "{ end upper"),
        ("c]tpl ", "съезд ", "] middle lower"),
        ("C}TPL ", "СЪЕЗД ", "} middle upper"),
        ("j,]trn ", "объект ", "] middle lower (with ,)"),
        ("J<}TRN ", "ОБЪЕКТ ", "} middle upper (with <)"),
        (";er ", "жук ", "; start lower"),
        (":ER ", "ЖУК ", ": start upper"),
        ("lj;lm ", "дождь ", "; middle lower"),
        ("LJ:LM ", "ДОЖДЬ ", ": middle upper"),
        ("yj; ", "нож ", "; end lower"),
        ("YJ: ", "НОЖ ", ": end upper"),
        ("'nj ", "это ", "' start lower"),
        ("\"NJ ", "ЭТО ", "\" start upper"),
        ("v'h ", "мэр ", "' middle lower"),
        ("V\"H ", "МЭР ", "\" middle upper"),
        ("fkj' ", "алоэ ", "' end lower"),
        ("FKJ\" ", "АЛОЭ ", "\" end upper"),
        (",fh ", "бар ", ", start lower"),
        ("<FH ", "БАР ", "< start upper"),
        ("k.,jdm ", "любовь ", "., middle lower"),
        ("K><JDM ", "ЛЮБОВЬ ", ">< middle upper"),
        ("kj, ", "лоб ", ", end lower"),
        ("KJ< ", "ЛОБ ", "< end upper"),
        (".u ", "юг ", ". start lower"),
        (">U ", "ЮГ ", "> start upper"),
        ("gjk. ", "полю ", ". end lower"),
        ("GJK> ", "ПОЛЮ ", "> end upper"),
        ("`; ", "ёж ", "` start lower"),
        ("~: ", "ЁЖ ", "~ start upper"),
        ("lf`n ", "даёт ", "` middle lower"),
        ("LF~N ", "ДАЁТ ", "~ middle upper"),
        ("vj` ", "моё ", "` end lower"),
        ("VJ~ ", "МОЁ ", "~ end upper"),
    ]
    for (typed, expected, label) in autoDictMatrix {
        let doc = SimulatedDocument(startID: kEN)
        doc.typeString(typed)
        checkEqual(doc.content, expected, "Auto \(label): \(typed)→ \(expected)")
        checkEqual(doc.currentID, kRU, "Auto \(label) switches to RU")

        // Also verify under simulated async TISSelectInputSource lag!
        let lagDoc = SimulatedDocument(startID: kEN, simulateAsyncSwitchLag: true)
        lagDoc.typeString(typed)
        lagDoc.flushPendingLayoutSwitch()
        checkEqual(lagDoc.content, expected, "Auto async-lag \(label): \(typed)→ \(expected)")
        checkEqual(lagDoc.currentID, kRU, "Auto async-lag \(label) ends in RU")
    }

    // 2. Non-dictionary abbreviations (must auto-switch without dictionary entries)
    let abbrevMatrix: [(String, String)] = [
        ("fr,", "акб"),
        ("FR<", "АКБ"),
        (";r[", "жкх"),
        (":R{", "ЖКХ"),
    ]
    for (typed, expected) in abbrevMatrix {
        let doc = SimulatedDocument(startID: kEN)
        doc.typeString(typed)
        checkEqual(doc.content, expected, "Auto abbrev (no space): \(typed) → \(expected)")
        checkEqual(doc.currentID, kRU, "Auto abbrev switches to RU: \(typed)")

        let docSp = SimulatedDocument(startID: kEN)
        docSp.typeString(typed + " ")
        checkEqual(docSp.content, expected + " ", "Auto abbrev (with space): \(typed)  → \(expected) ")

        let lagDoc = SimulatedDocument(startID: kEN, simulateAsyncSwitchLag: true)
        lagDoc.typeString(typed + " ")
        lagDoc.flushPendingLayoutSwitch()
        checkEqual(lagDoc.content, expected + " ", "Auto abbrev async-lag: \(typed)  → \(expected) ")
    }

    for (typed, expected) in [("[p ", "хз "), ("{P ", "ХЗ ")] {
        let doc = SimulatedDocument(startID: kEN)
        doc.typeString(typed)
        checkEqual(doc.content, expected, "Auto 2-char abbrev: \(typed)→ \(expected)")
        checkEqual(doc.currentID, kRU, "Auto 2-char abbrev switches to RU: \(typed)")
    }

    // 3. SingleLetterRules context classification treats trailing < / > on words as letters, not math
    checkEqual(SingleLetterRules.classifyContextToken("FR<"), .latin, "classifyContextToken(FR<) == .latin")
    checkEqual(SingleLetterRules.classifyContextToken("KJ<"), .latin, "classifyContextToken(KJ<) == .latin")
    checkEqual(SingleLetterRules.classifyContextToken("<"), .mathOrDigit, "classifyContextToken(<) == .mathOrDigit")
    checkEqual(SingleLetterRules.classifyContextToken("5<10"), .mathOrDigit, "classifyContextToken(5<10) == .mathOrDigit")
    checkEqual(SingleLetterRules.classifyContextToken("a<b"), .mathOrDigit, "classifyContextToken(a<b) == .mathOrDigit")
    checkEqual(SingleLetterRules.classifyContextToken("List<T>"), .mathOrDigit, "classifyContextToken(List<T>) == .mathOrDigit")
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Group 3: Bug 2 — Auto-exception poisoning & management
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

suite("Bug 2 — Auto-exception poisoning & management") {
    let (ud1, name1) = makeIsolatedDefaults()
    defer { ud1.removePersistentDomain(forName: name1) }

    var fakeNow = Date(timeIntervalSince1970: 1_000_000)
    let store = WordExceptionStore(defaults: ud1, now: { fakeNow })

    // Reject mixed Cyrillic + Latin
    for bad in ["прbdtn", "gitрги", "loб", "аb"] {
        check(!WordExceptionStore.isValidAutoException(bad), "Reject mixed auto-exception: \(bad)")
    }

    // Reject unconverted special characters
    for bad in ["[а[а", "а[а[а", "[f[f", "f[f[f", "ло,", "kj,", "a;b", "a'b", "a]b"] {
        check(!WordExceptionStore.isValidAutoException(bad), "Reject special-char auto-exception: \(bad)")
    }

    // Reject corrupted sources
    for _ in 0..<10 {
        _ = store.recordManualCorrection(from: "[а[а", to: "хаха")
        _ = store.recordManualCorrection(from: "прbdtn", to: "привет")
        _ = store.recordManualCorrection(from: "хаха", to: "[а[а")
        _ = store.recordManualCorrection(from: "привет", to: "прbdtn")
    }
    check(store.wordExceptions.isEmpty, "Corrupted sources/targets never added even after 10 attempts")
    check(store.learnedCorrectionCounts.isEmpty, "Corrupted sources/targets never increment learning counters")

    // Threshold check: 5 identical clean corrections required
    for attempt in 1...4 {
        fakeNow = fakeNow.addingTimeInterval(30)
        let added = store.recordManualCorrection(from: "пшерги", to: "github")
        check(!added, "Not added after \(attempt)/5 corrections")
        check(!store.contains("github"), "github absent after \(attempt)/5 corrections")
    }
    fakeNow = fakeNow.addingTimeInterval(30)
    let addedFifth = store.recordManualCorrection(from: "пшерги", to: "github")
    check(addedFifth, "Added on 5th identical clean correction")
    check(store.contains("github"), "github present in wordExceptions")
    check(store.isAutoLearned("github"), "github marked as auto-learned")

    // Toggle-back cancellation within undo window
    fakeNow = fakeNow.addingTimeInterval(30)
    _ = store.recordManualCorrection(from: "азы", to: "fps")
    checkEqual(store.learnedCorrectionCounts["азы→fps"], 1, "Initial азы→fps count is 1")
    fakeNow = fakeNow.addingTimeInterval(2)
    _ = store.recordManualCorrection(from: "fps", to: "азы")
    checkEqual(store.learnedCorrectionCounts["азы→fps"], nil, "Immediate toggle-back cancels азы→fps increment")
    check(!store.contains("fps"), "fps not auto-added after toggle-back")

    // Legacy sanitization on load()
    let (ud2, name2) = makeIsolatedDefaults()
    defer { ud2.removePersistentDomain(forName: name2) }
    ud2.set(["[а[а", "f[f[f", "прbdtn", "github", "fps", "c++"], forKey: WordExceptionStore.wordsKey)
    ud2.set(["[а[а", "f[f[f", "прbdtn", "github"], forKey: WordExceptionStore.autoWordsKey)
    ud2.set(["[а[а→хаха": 2, "прbdtn→привет": 2, "азы→fps": 2], forKey: WordExceptionStore.learningKey)

    let legacyStore = WordExceptionStore(defaults: ud2)
    checkEqual(legacyStore.sortedWords, ["c++", "fps", "github"], "Legacy sanitization purges poisoned entries and keeps valid manual entries")
    check(legacyStore.isAutoLearned("github"), "Valid auto entry github preserved")
    checkEqual(legacyStore.learnedCorrectionCounts, ["азы→fps": 2], "Only valid learning counter preserved")

    // clearAutoExceptions() preserves manual exceptions and clears auto + counters
    legacyStore.clearAutoExceptions()
    checkEqual(legacyStore.sortedWords, ["c++", "fps"], "clearAutoExceptions removes auto words and keeps manual words")
    checkEqual(legacyStore.autoCount, 0, "autoCount is 0 after clearAutoExceptions")
    check(legacyStore.learnedCorrectionCounts.isEmpty, "learning counters cleared by clearAutoExceptions")

    // clearAll() clears everything
    legacyStore.clearAll()
    check(legacyStore.sortedWords.isEmpty, "clearAll removes all exceptions")
    check(!legacyStore.hasAutoOrLearningData, "hasAutoOrLearningData is false after clearAll")
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Group 4: Bug 3 — Single-letter Russian words
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

suite("Bug 3 — Single-letter Russian words & code/math guards") {
    // Core required phrase (all EN)
    let doc1 = SimulatedDocument(startID: kEN)
    doc1.typeString("z b ns lhepmz ")
    checkEqual(doc1.content, "я и ты друзья ", "All EN: z b ns lhepmz → я и ты друзья")

    // EN single-letters + Single-Shift to RU + RU words
    let doc2 = SimulatedDocument(startID: kEN)
    doc2.typeString("z b ")
    doc2.singleShift()
    doc2.typeString("ты друзья")
    checkEqual(doc2.content, "я и ты друзья", "z b (EN) + Single-Shift + ты друзья → я и ты друзья")

    // EN single-letters + mid-word auto-switch on друзья
    let doc3 = SimulatedDocument(startID: kEN)
    doc3.typeString("z b lhepmz")
    checkEqual(doc3.content, "я и друзья", "z b lhepmz → я и друзья (mid-word chain)")

    // Capital Z
    let doc4 = SimulatedDocument(startID: kEN)
    doc4.typeString("Z b ")
    doc4.singleShift()
    doc4.typeString("ты друзья")
    checkEqual(doc4.content, "Я и ты друзья", "Capital Z: Z b ты друзья → Я и ты друзья")

    // All 7 mappings after Russian context (lowercase & uppercase)
    let afterRuCases: [(String, String)] = [
        ("z ", "я "), ("Z ", "Я "),
        ("b ", "и "), ("B ", "И "),
        ("d ", "в "), ("D ", "В "),
        ("c ", "с "), ("C ", "С "),
        ("r ", "к "), ("R ", "К "),
        ("e ", "у "), ("E ", "У "),
        ("j ", "о "), ("J ", "О "),
    ]
    for (en, ru) in afterRuCases {
        let d = SimulatedDocument(startID: kRU)
        d.typeString("привет ")
        d.singleShift()
        d.typeString(en)
        checkEqual(d.content, "привет \(ru)", "After RU context: привет \(en)→ привет \(ru)")
    }

    // Forbidden single-letter English words & math variables (after and before RU)
    for letter in ["a", "I", "x", "y"] {
        let after = SimulatedDocument(startID: kRU)
        after.typeString("привет ")
        after.singleShift()
        after.typeString("\(letter) ")
        checkEqual(after.content, "привет \(letter) ", "Forbidden after RU stays: привет \(letter)")

        let before = SimulatedDocument(startID: kEN)
        before.typeString("\(letter) ")
        before.singleShift()
        before.typeString("дома")
        checkEqual(before.content, "\(letter) дома", "Forbidden before RU stays: \(letter) дома")
    }

    // Math, digits, and code expressions must NEVER convert single-letter tokens
    let guardPhrases: [(start: String, text: String)] = [
        (kEN, "z = 1"),
        (kEN, "x = b + c"),
        (kEN, "a + b = c"),
        (kEN, "(z)"),
        (kEN, "5 c "),
        (kEN, "2b "),
        (kEN, "b2 "),
        (kEN, "b.x "),
        (kEN, "a.b "),
        (kEN, "c++ "),
        (kEN, "e-mail "),
        (kEN, "z-index "),
        (kEN, "b/w "),
        (kEN, "if (c < 10 && j > 0)"),
        (kEN, "let z be "),
    ]
    for (start, phrase) in guardPhrases {
        let d = SimulatedDocument(startID: start)
        d.typeString(phrase)
        checkEqual(d.content, phrase, "Math/code guard preserves: \(String(reflecting: phrase))")
    }

    let mixedGuards = [
        "(b)", "b=1", "b+1", "b-1", "b*2", "b/2", "5 c "
    ]
    for expr in mixedGuards {
        let d = SimulatedDocument(startID: kRU)
        d.typeString("привет ")
        d.singleShift()
        d.typeString(expr)
        checkEqual(d.content, "привет \(expr)", "RU + math/code guard preserves: привет \(expr)")
    }
}

print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
print("Results: \(totalTests - failedTests)/\(totalTests) passed, \(failedTests) failed")
print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
exit(failedTests == 0 ? 0 : 1)
