// ══════════════════════════════════════════════════════════════════
//  LayoutCore.swift — SalukaKey
//  Core layout conversion, tokenization, heuristics, single-letter
//  context rules, and word-exception management.
// ══════════════════════════════════════════════════════════════════

import AppKit
import Carbon
import Foundation

// TISCreateInputSourceList is not auto-bridged into Swift;
// we import it via @_silgen_name (it was renamed from TISCopyInputSourceList
// in the dyld shared cache on modern macOS).
@_silgen_name("TISCreateInputSourceList")
func TISCreateInputSourceList(
    _ properties: CFDictionary,
    _ includeAllInstalled: Bool
) -> Unmanaged<CFArray>

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Constants
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Minimum characters for the spell-check fast path while typing.
let kAutoSwitchMinChars = 3

/// Minimum characters for the frequency/vowel fallback.
let kAutoSwitchFreqMinChars = 4

/// Minimum characters for a whole-word correction at a boundary.
let kBoundaryMinChars = 2

/// Number of identical manual double-Shift corrections required
/// before a word is added automatically to the exception list.
let kAutoLearnThreshold = 5

/// Window (seconds) within which reversing a manual conversion
/// cancels the previous auto-learn increment.
let kManualUndoWindowSeconds: TimeInterval = 10.0

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - KeyStroke & TypedChar
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// A single keystroke recorded in the word buffer.
struct KeyStroke: Equatable {
    let keyCode: UInt16
    let character: Character
    let shifted: Bool
    /// Case of the character that was actually produced. This is not
    /// the same as `shifted`: Caps Lock also changes the case, and
    /// the target layout must reproduce the same case.
    let uppercase: Bool

    init(keyCode: UInt16,
         character: Character,
         shifted: Bool,
         uppercase: Bool? = nil) {
        self.keyCode = keyCode
        self.character = character
        self.shifted = shifted
        self.uppercase = uppercase ??
            (character.isLetter ? character.isUppercase : shifted)
    }
}

/// A character the user typed, stored so that a double-Shift or
/// retroactive single-letter conversion can rebuild text accurately.
struct TypedChar: Equatable {
    let character: Character
    let sourceID: String?
    let keyCode: UInt16
    let shifted: Bool
    let uppercase: Bool
    let manuallyConverted: Bool

    init(character: Character,
         sourceID: String?,
         keyCode: UInt16,
         shifted: Bool,
         uppercase: Bool? = nil,
         manuallyConverted: Bool = false) {
        self.character = character
        self.sourceID = sourceID
        self.keyCode = keyCode
        self.shifted = shifted
        self.uppercase = uppercase ??
            (character.isLetter ? character.isUppercase : shifted)
        self.manuallyConverted = manuallyConverted
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - SwitchRecord
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Remembers the most recent automatic or manual layout switch.
struct SwitchRecord: Equatable {
    let previousSourceID: String
    let newSourceID: String
    let timestamp: Date
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Unicode helpers
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

extension Character {
    /// True for Basic Latin letters (A-Z, a-z).
    var isLatinLetter: Bool {
        guard let s = unicodeScalars.first else { return false }
        return (0x0041...0x005A).contains(s.value) ||   // A–Z
               (0x0061...0x007A).contains(s.value)      // a–z
    }

    /// True for Cyrillic letters (U+0400 – U+04FF).
    var isCyrillicLetter: Bool {
        guard let s = unicodeScalars.first else { return false }
        return (0x0400...0x04FF).contains(s.value)
    }

    /// True for English vowels (case-insensitive).
    var isEnglishVowel: Bool {
        "aeiouAEIOU".contains(self)
    }

    /// True for Russian vowels (case-insensitive).
    var isRussianVowel: Bool {
        "аеёиоуыэюяАЕЁИОУЫЭЮЯ".contains(self)
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Script enum
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// The dominant script of a keyboard layout, inferred from its
/// character map.
enum LayoutScript: Equatable {
    case latin
    case cyrillic
    case other
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - SpellChecking
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

protocol SpellChecking {
    func isValidWord(_ word: String, language: String) -> Bool
    func hasCompletions(_ prefix: String, language: String) -> Bool
}

/// System `NSSpellChecker` implementation with thread-safe caches.
final class SystemSpellChecker: SpellChecking {
    private var spellCache: [String: Bool] = [:]
    private var completionCache: [String: Bool] = [:]
    private let cacheLock = NSLock()
    private let cacheLimit = 4096

    func isValidWord(_ word: String, language: String) -> Bool {
        let key = "\(language):\(word)"
        cacheLock.lock()
        if let cached = spellCache[key] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let range = NSSpellChecker.shared.checkSpelling(
            of: word,
            startingAt: 0,
            language: language,
            wrap: false,
            inSpellDocumentWithTag: 0,
            wordCount: nil)
        let result = range.location == NSNotFound

        cacheLock.lock()
        if spellCache.count >= cacheLimit {
            spellCache.removeAll(keepingCapacity: true)
        }
        spellCache[key] = result
        cacheLock.unlock()
        return result
    }

    func hasCompletions(_ prefix: String, language: String) -> Bool {
        let key = "\(language):\(prefix)"
        cacheLock.lock()
        if let cached = completionCache[key] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let range = NSRange(location: 0, length: prefix.utf16.count)
        let completions = NSSpellChecker.shared.completions(
            forPartialWordRange: range,
            in: prefix,
            language: language,
            inSpellDocumentWithTag: 0)
        let result = !(completions?.isEmpty ?? true)

        cacheLock.lock()
        if completionCache.count >= cacheLimit {
            completionCache.removeAll(keepingCapacity: true)
        }
        completionCache[key] = result
        cacheLock.unlock()
        return result
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - InputSourceManager
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Wraps the Text Input Source (TIS*) C API with safe Swift helpers.
/// Builds per-layout character maps via `UCKeyTranslate` so that
/// we can transliterate text between layouts by physical key position.
final class InputSourceManager {

    /// keycode → Character for both unshifted and shifted states.
    struct CharacterMap {
        let unshifted: [UInt16: Character]    // keycode → char  (no shift)
        let shifted:   [UInt16: Character]    // keycode → char  (shift held)
        let reverseUnshifted: [Character: UInt16]
        let reverseShifted:   [Character: UInt16]
        let script: LayoutScript

        init(unshifted: [UInt16: Character],
             shifted: [UInt16: Character],
             reverseUnshifted: [Character: UInt16]? = nil,
             reverseShifted: [Character: UInt16]? = nil,
             script: LayoutScript) {
            self.unshifted = unshifted
            self.shifted = shifted
            if let revUn = reverseUnshifted {
                self.reverseUnshifted = revUn
            } else {
                var built: [Character: UInt16] = [:]
                for kc in unshifted.keys.sorted() {
                    if let ch = unshifted[kc], built[ch] == nil {
                        built[ch] = kc
                    }
                }
                self.reverseUnshifted = built
            }
            if let revSh = reverseShifted {
                self.reverseShifted = revSh
            } else {
                var built: [Character: UInt16] = [:]
                for kc in shifted.keys.sorted() {
                    if let ch = shifted[kc], built[ch] == nil {
                        built[ch] = kc
                    }
                }
                self.reverseShifted = built
            }
            self.script = script
        }
    }

    /// Cached maps keyed by InputSourceID.
    private(set) var maps: [String: CharacterMap] = [:]

    /// Optional in-memory layout mode for deterministic unit tests.
    private let customOrder: [String]?
    private var customCurrentID: String?

    init() {
        self.customOrder = nil
        self.customCurrentID = nil
        rebuildMaps()
    }

    init(customMaps: [(id: String, map: CharacterMap)],
         currentID: String? = nil) {
        self.customOrder = customMaps.map { $0.id }
        var built: [String: CharacterMap] = [:]
        for entry in customMaps {
            built[entry.id] = entry.map
        }
        self.maps = built
        self.customCurrentID = currentID ?? customMaps.first?.id
    }

    // ── Bidirectional EN ↔ RU punctuation-letter tables ─────

    /// EN→RU pairs that live on punctuation keys (with Shift variants).
    static let enToRuLetterPunctuation: [Character: Character] = [
        "[": "х", "{": "Х",
        "]": "ъ", "}": "Ъ",
        ";": "ж", ":": "Ж",
        "'": "э", "\"": "Э",
        ",": "б", "<": "Б",
        ".": "ю", ">": "Ю",
        "`": "ё", "~": "Ё",
    ]

    /// Exact inverse RU→EN table for the 7 punctuation-letter pairs.
    static let ruToEnLetterPunctuation: [Character: Character] = [
        "х": "[", "Х": "{",
        "ъ": "]", "Ъ": "}",
        "ж": ";", "Ж": ":",
        "э": "'", "Э": "\"",
        "б": ",", "Б": "<",
        "ю": ".", "Ю": ">",
        "ё": "`", "Ё": "~",
    ]

    static let enLetterPunctuationChars: Set<Character> =
        Set(enToRuLetterPunctuation.keys)

    // ── Querying sources ─────────────────────────────────────

    /// All selectable, enabled keyboard input sources.
    func enabledSources() -> [TISInputSource] {
        guard customOrder == nil else { return [] }
        let conditions: [String: Any] = [
            kTISPropertyInputSourceCategory as String:
                kTISCategoryKeyboardInputSource as String,
            kTISPropertyInputSourceIsEnabled as String: true,
            kTISPropertyInputSourceIsSelectCapable as String: true
        ]

        let cfArray = TISCreateInputSourceList(
            conditions as CFDictionary, false
        ).takeRetainedValue()
        guard let list = cfArray as? [TISInputSource] else { return [] }
        return list
    }

    /// Currently active keyboard input source.
    func currentSource() -> TISInputSource? {
        guard customOrder == nil else { return nil }
        return TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
    }

    /// InputSourceID string (e.g. "com.apple.keylayout.US").
    func sourceID(_ src: TISInputSource) -> String? {
        guard let raw = TISGetInputSourceProperty(src, kTISPropertyInputSourceID)
        else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    /// Localised human-readable name (e.g. "U.S.", "Russian").
    func sourceName(_ src: TISInputSource) -> String? {
        guard let raw = TISGetInputSourceProperty(src, kTISPropertyLocalizedName)
        else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    /// The InputSourceID of the currently active source, or nil.
    func currentSourceID() -> String? {
        if customOrder != nil { return customCurrentID }
        return currentSource().flatMap { sourceID($0) }
    }

    // ── Selecting sources ────────────────────────────────────

    func select(_ src: TISInputSource) -> OSStatus {
        TISSelectInputSource(src)
    }

    /// Cycle to the next enabled keyboard source and return its ID.
    @discardableResult
    func cycleToNext() -> TISInputSource? {
        if let order = customOrder {
            guard order.count > 1, let cur = customCurrentID else { return nil }
            let idx = order.firstIndex(of: cur) ?? 0
            customCurrentID = order[(idx + 1) % order.count]
            return nil
        }

        let sources = enabledSources()
        guard sources.count > 1,
              let curID = currentSourceID() else { return nil }

        let idx = sources.firstIndex(where: { sourceID($0) == curID }) ?? 0
        let next = sources[(idx + 1) % sources.count]
        _ = select(next)
        return next
    }

    /// Activate a specific input source by its ID.
    @discardableResult
    func selectByID(_ id: String) -> Bool {
        if let order = customOrder {
            guard order.contains(id) else { return false }
            customCurrentID = id
            return true
        }
        guard let src = enabledSources().first(where: { sourceID($0) == id })
        else { return false }
        return select(src) == noErr
    }

    // ── Character maps ───────────────────────────────────────

    /// Rebuild character maps for every enabled keyboard source.
    func rebuildMaps() {
        guard customOrder == nil else { return }
        let sources = enabledSources()
        let ids = sources.compactMap { sourceID($0) }
        if !maps.isEmpty && Set(ids) == Set(maps.keys) { return }

        maps.removeAll()
        for src in sources {
            guard let id = sourceID(src),
                  let map = buildMap(for: src) else { continue }
            maps[id] = map
        }
        if maps.isEmpty {
            NSLog("[SalukaKey] Warning: could not build character maps "
                + "for any enabled input source.")
        }
    }

    /// True when this physical key produces a letter in at least one
    /// enabled layout.
    func isPossibleLetterKey(_ keyCode: UInt16, shifted: Bool) -> Bool {
        for map in maps.values {
            let ch = shifted ? map.shifted[keyCode] : map.unshifted[keyCode]
            if ch?.isLetter == true { return true }
        }
        return false
    }

    /// True when a punctuation key belongs inside the current token
    /// (either it produces a letter in another layout, or — when the
    /// active layout is Latin — it is one of the 14 explicit EN
    /// punctuation-letter characters).
    func isTokenPunctuationKey(keyCode: UInt16,
                               shifted: Bool,
                               character: Character,
                               currentSourceID: String? = nil) -> Bool {
        if isPossibleLetterKey(keyCode, shifted: shifted) {
            return true
        }
        if let id = currentSourceID, script(forSourceID: id) == .cyrillic {
            return false
        }
        return Self.enLetterPunctuationChars.contains(character)
    }

    /// Translate a single Character from one layout to another by
    /// matching its physical key position (keycode + shift state).
    func translate(_ ch: Character,
                   from srcID: String,
                   to dstID: String) -> Character? {
        guard let srcMap = maps[srcID],
              let dstMap = maps[dstID] else { return nil }

        if let kc = srcMap.reverseUnshifted[ch] {
            return dstMap.unshifted[kc]
        }
        if let kc = srcMap.reverseShifted[ch] {
            return dstMap.shifted[kc]
        }
        return nil
    }

    /// Translate an entire string between two layouts.
    func translateString(_ text: String,
                         from srcID: String,
                         to dstID: String) -> String {
        String(text.map { translate($0, from: srcID, to: dstID) ?? $0 })
    }

    /// Enabled sources that have a usable character map, in system order.
    func orderedSources() -> [(id: String, script: LayoutScript)] {
        if let order = customOrder {
            return order.compactMap { id in
                guard let map = maps[id] else { return nil }
                return (id, map.script)
            }
        }
        return enabledSources().compactMap { src in
            guard let id = sourceID(src), let map = maps[id] else {
                return nil
            }
            return (id, map.script)
        }
    }

    /// Pick the best (source, destination) layout pair for `text`.
    func conversionPair(
        for text: String,
        preferredSourceID: String?
    ) -> (src: String, dst: String)? {
        let sources = orderedSources()
        guard sources.count >= 2 else { return nil }

        var latin = 0
        var cyrillic = 0
        for ch in text where ch.isLetter {
            if ch.isLatinLetter         { latin += 1 }
            else if ch.isCyrillicLetter { cyrillic += 1 }
        }

        let srcID: String
        let dstID: String

        if latin > 0 || cyrillic > 0 {
            let wanted: LayoutScript = latin >= cyrillic ? .latin : .cyrillic
            let opposite: LayoutScript =
                wanted == .latin ? .cyrillic : .latin

            if let preferred = preferredSourceID,
               sources.first(where: { $0.id == preferred })?.script == wanted {
                srcID = preferred
            } else if let current = currentSourceID(),
                      sources.first(where: { $0.id == current })?.script
                        == wanted {
                srcID = current
            } else if let first = sources.first(where: { $0.script == wanted }) {
                srcID = first.id
            } else {
                return nil
            }

            let after = sourcesAfter(srcID, in: sources)
            if let destination = after.first(where: { $0.script == opposite })
                ?? after.first(where: { $0.id != srcID }) {
                dstID = destination.id
            } else {
                return nil
            }
        } else if preferredSourceID == nil,
                  text.contains(where: {
                      Self.enLetterPunctuationChars.contains($0)
                  }),
                  let latinSrc = sources.first(where: { $0.script == .latin }),
                  let cyrDst = sourcesAfter(latinSrc.id, in: sources)
                    .first(where: { $0.script == .cyrillic }) {
            srcID = latinSrc.id
            dstID = cyrDst.id
        } else {
            guard let preferred = preferredSourceID ?? currentSourceID(),
                  sources.contains(where: { $0.id == preferred }),
                  let destination = sourcesAfter(preferred, in: sources).first
            else { return nil }
            srcID = preferred
            dstID = destination.id
        }

        return (srcID, dstID)
    }

    /// Translate one character for a whole-token conversion.
    /// The explicit bidirectional EN↔RU punctuation table takes
    /// precedence over the reverse keycode map.
    func translateTokenCharacter(_ ch: Character,
                                 from srcID: String,
                                 to dstID: String) -> Character {
        guard let src = maps[srcID], let dst = maps[dstID] else {
            return translate(ch, from: srcID, to: dstID) ?? ch
        }
        if src.script == .latin && dst.script == .cyrillic,
           let hard = Self.enToRuLetterPunctuation[ch] {
            return hard
        }
        if src.script == .cyrillic && dst.script == .latin,
           let hard = Self.ruToEnLetterPunctuation[ch] {
            return hard
        }
        return translate(ch, from: srcID, to: dstID) ?? ch
    }

    /// Convert a whole token (word) between layouts.
    /// Every character is translated without trimming or skipping
    /// leading/trailing punctuation-letters.
    private func convertToken(_ token: String,
                              from srcID: String,
                              to dstID: String) -> String {
        String(token.map {
            translateTokenCharacter($0, from: srcID, to: dstID)
        })
    }

    /// Convert arbitrary text between two layouts. Whitespace is
    /// preserved; each non-whitespace token is converted completely.
    func convertText(_ text: String,
                     from srcID: String,
                     to dstID: String) -> String {
        var out = ""
        var token = ""

        func flush() {
            guard !token.isEmpty else { return }
            out += convertToken(token, from: srcID, to: dstID)
            token = ""
        }

        for ch in text {
            if ch.isWhitespace {
                flush()
                out.append(ch)
            } else {
                token.append(ch)
            }
        }
        flush()
        return out
    }

    /// Convert typed characters preserving physical `keyCode`, `shifted`,
    /// and actual `uppercase` state (including Caps Lock).
    func convertTypedToken(_ chars: [TypedChar],
                           from srcID: String,
                           to dstID: String) -> [TypedChar] {
        chars.map { tc in
            let mapped: Character
            if tc.keyCode != 0,
               let base = character(forKeyCode: tc.keyCode,
                                    shifted: tc.shifted,
                                    inSourceID: dstID) {
                if base.isLetter {
                    let s = String(base)
                    let cased = tc.uppercase ? s.uppercased() : s.lowercased()
                    mapped = cased.first ?? base
                } else {
                    mapped = base
                }
            } else {
                mapped = translateTokenCharacter(tc.character,
                                                 from: srcID,
                                                 to: dstID)
            }
            return TypedChar(
                character: mapped,
                sourceID: dstID,
                keyCode: tc.keyCode,
                shifted: tc.shifted,
                uppercase: mapped.isLetter ? mapped.isUppercase : tc.shifted,
                manuallyConverted: true
            )
        }
    }

    /// Sources after `id`, wrapping around to the beginning.
    private func sourcesAfter(
        _ id: String,
        in sources: [(id: String, script: LayoutScript)]
    ) -> [(id: String, script: LayoutScript)] {
        guard sources.count > 1,
              let index = sources.firstIndex(where: { $0.id == id })
        else { return sources }
        return (1..<sources.count).map {
            sources[(index + $0) % sources.count]
        }
    }

    /// Map a keycode (+ shift flag) to a character in the given layout.
    func character(forKeyCode kc: UInt16,
                   shifted: Bool,
                   inSourceID id: String) -> Character? {
        guard let m = maps[id] else { return nil }
        return shifted ? m.shifted[kc] : m.unshifted[kc]
    }

    /// Dominant script of a layout ID, if known.
    func script(forSourceID id: String) -> LayoutScript? {
        maps[id]?.script
    }

    // ── Private: UCKeyTranslate wrapper ──────────────────────

    private func buildMap(for src: TISInputSource) -> CharacterMap? {
        guard let ptr = TISGetInputSourceProperty(
            src, kTISPropertyUnicodeKeyLayoutData
        ) else { return nil }

        let data = Unmanaged<CFData>.fromOpaque(ptr)
            .takeUnretainedValue() as Data

        return data.withUnsafeBytes { raw -> CharacterMap? in
            guard let uchr = raw.baseAddress?
                    .assumingMemoryBound(to: UCKeyboardLayout.self)
            else { return nil }

            let kbdType = UInt32(LMGetKbdType())
            var unshifted: [UInt16: Character] = [:]
            var shifted:   [UInt16: Character] = [:]

            for keyCode: UInt16 in 0..<128 {
                if let ch = ucKeyTranslate(uchr, keyCode,
                                           modifiers: 0,
                                           kbdType: kbdType) {
                    unshifted[keyCode] = ch
                }
                if let ch = ucKeyTranslate(uchr, keyCode,
                                           modifiers: 2,
                                           kbdType: kbdType) {
                    shifted[keyCode] = ch
                }
            }

            var latinN = 0, cyrN = 0
            for ch in unshifted.values {
                if ch.isLatinLetter    { latinN += 1 }
                if ch.isCyrillicLetter { cyrN += 1 }
            }
            let script: LayoutScript
            if latinN > cyrN && latinN > 5    { script = .latin }
            else if cyrN > latinN && cyrN > 5 { script = .cyrillic }
            else                              { script = .other }

            return CharacterMap(unshifted: unshifted,
                                shifted:   shifted,
                                script: script)
        }
    }

    /// Low-level UCKeyTranslate call for a single keycode.
    private func ucKeyTranslate(
        _ layout: UnsafePointer<UCKeyboardLayout>,
        _ keyCode: UInt16,
        modifiers: UInt32,
        kbdType: UInt32
    ) -> Character? {
        var deadKey: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var len = 0

        let status = UCKeyTranslate(
            layout,
            keyCode,
            UInt16(kUCKeyActionDown),
            modifiers,
            kbdType,
            UInt32(kUCKeyTranslateNoDeadKeysBit),
            &deadKey,
            4,
            &len,
            &chars
        )

        guard status == noErr, len > 0 else { return nil }
        let s = String(utf16CodeUnits: chars, count: len)
        guard let ch = s.first,
              !ch.isNewline, ch != "\0" else { return nil }
        return ch
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - LanguageHeuristics
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Scoring engine to decide whether a sequence of keystrokes was
/// typed on the wrong keyboard layout.
enum LanguageHeuristics {

    /// Replaceable in tests for deterministic spell-checking.
    static var spellChecker: SpellChecking = SystemSpellChecker()

    /// English letter frequencies (per-thousand, scaled max ≈ 127).
    private static let enFreq: [Character: Double] = [
        "e": 127, "t": 91, "a": 82, "o": 75, "i": 70,
        "n": 67,  "s": 63, "h": 61, "r": 60, "d": 43,
        "l": 40,  "c": 28, "u": 28, "m": 24, "w": 24,
        "f": 22,  "g": 20, "y": 20, "p": 19, "b": 15,
        "v": 10,  "k":  8, "j":  2, "x":  2, "q":  1,
        "z":  1,
    ]

    /// Russian letter frequencies (per-thousand, scaled max ≈ 110).
    private static let ruFreq: [Character: Double] = [
        "о": 110, "е": 85, "а": 80, "и": 74, "н": 67,
        "т": 63,  "с": 55, "р": 47, "в": 45, "л": 44,
        "к": 35,  "м": 32, "д": 30, "п": 28, "у": 26,
        "я": 20,  "ы": 19, "ь": 17, "г": 17, "з": 16,
        "б": 16,  "ч": 15, "й": 12, "х": 10, "ж":  9,
        "ш":  7,  "ю":  6, "ц":  5, "щ":  4, "э":  3,
        "ф":  3,  "ё":  3, "ъ":  1,
    ]

    private static let kFreqRatioThreshold: Double = 1.5
    private static let kPunctFallbackFreqRatioThreshold: Double = 1.4
    private static let latinTrailingSentencePunct: Set<Character> = [
        ",", ".", ";", ":", "'", "\""
    ]
    private static let cyrillicTrailingSentencePunct: Set<Character> = [
        ",", ".", ";", ":"
    ]
    private static let strongPunctKeys: Set<Character> = [
        "[", "{", ";", ":", "`", "~"
    ]
    private static let implausibleRuStarts: Set<Character> = ["ъ", "ь", "ы"]

    /// Result of one heuristic run, with a trace for the input log.
    struct Decision {
        let targetID: String?
        let trace: String
    }

    /// Load the system spelling dictionaries before the first word.
    static func warmUpSpellChecker() {
        DispatchQueue.main.async {
            _ = spellChecker.isValidWord("test", language: "en")
            _ = spellChecker.isValidWord("тест", language: "ru")
        }
    }

    // ── Public API ───────────────────────────────────────────

    /// Analyse the full token buffer (including punctuation-letter keys)
    /// and return a decision plus a trace for logging.
    static func suggestedLayout(
        buffer: [KeyStroke],
        currentSourceID: String,
        mgr: InputSourceManager,
        atBoundary: Bool = false
    ) -> Decision? {
        let minimum = atBoundary ? kBoundaryMinChars : kAutoSwitchMinChars
        guard buffer.count >= minimum else { return nil }

        let bufferChars = buffer.map { $0.character }
        let curLetters = bufferChars.filter { $0.isLetter }
        let rawWord = String(bufferChars)

        guard let curMap = mgr.maps[currentSourceID] else { return nil }

        let curScript: LayoutScript
        if !curLetters.isEmpty,
           curLetters.allSatisfy({ $0.isCyrillicLetter }) {
            curScript = .cyrillic
        } else if !curLetters.isEmpty,
                  curLetters.allSatisfy({ $0.isLatinLetter }) {
            curScript = .latin
        } else {
            curScript = curMap.script
        }

        let sourceEval = evaluateSourceToken(
            bufferChars,
            script: curScript,
            atBoundary: atBoundary
        )
        let curValid = sourceEval.valid
        let curHasCompletions = sourceEval.hasCompletions

        let curFreqScore = frequencyScore(bufferChars, script: curScript)
        let curVowelRatio = vowelRatio(bufferChars, script: curScript)

        var bestID: String?
        var bestScore: Double = 0
        var trace: [String] = [
            "\(atBoundary ? "BOUNDARY" : "AUTO") word=\"\(rawWord)\" "
            + "layout=\(currentSourceID)"
            + " curValid=\(validText(curValid))"
            + " prefix=\(curHasCompletions ? "yes" : "no")"
        ]

        for (otherID, otherMap) in mgr.maps
            where otherID != currentSourceID
        {
            let otherChars: [Character] = buffer.compactMap { stroke in
                mgr.character(forKeyCode: stroke.keyCode,
                              shifted: stroke.shifted,
                              inSourceID: otherID)
            }
            guard otherChars.count == buffer.count else { continue }

            let otherLetters = otherChars.filter { $0.isLetter }
            guard otherLetters.count >= minimum else { continue }
            guard Double(otherLetters.count) / Double(buffer.count) >= 0.80
            else { continue }

            let nativeRatio = scriptMatchRatio(otherLetters,
                                               script: otherMap.script)
            guard nativeRatio >= 0.80 else { continue }

            let otherValid = isValidWord(otherLetters,
                                         script: otherMap.script)
            let otherHasCompletions = (otherValid == false)
                ? hasCompletions(otherLetters, script: otherMap.script)
                : false
            let otherFreqScore = frequencyScore(otherLetters,
                                                script: otherMap.script)
            let otherVowelRatio = vowelRatio(otherLetters,
                                             script: otherMap.script)
            let freqRatio = (curFreqScore > 0)
                ? otherFreqScore / curFreqScore
                : (otherFreqScore > 0 ? 999 : 0)

            var decision = "keep"
            var score = 0.0

            // ── 1. Spell-check fast path (primary) ─────────
            if curValid == false && otherValid == true {
                if curHasCompletions {
                    decision = "keep(prefix)"
                } else {
                    decision = "SWITCH(spell)"
                    score = 1000.0 + freqRatio
                }
            } else if curValid == true {
                decision = "keep(spell)"
            } else if curValid == false
                        && isNonDictionaryPunctFallback(
                            curScript: curScript,
                            otherScript: otherMap.script,
                            bufferChars: bufferChars,
                            curLettersCount: curLetters.count,
                            otherLetters: otherLetters,
                            nativeRatio: nativeRatio,
                            curVowelRatio: curVowelRatio,
                            otherVowelRatio: otherVowelRatio,
                            freqRatio: freqRatio,
                            atBoundary: atBoundary
                        ) {
                // ── 2. Non-dictionary punctuation-letter fallback ──
                // Handles Russian abbreviations & slang containing EN
                // punctuation-letter keys (fr, → акб, FR< → АКБ,
                // ;r[ → жкх, :R{ → ЖКХ, [p → хз, {P → ХЗ, [f[f → хаха).
                decision = "SWITCH(punct-freq)"
                score = 500.0 + freqRatio
            } else if !atBoundary
                        && buffer.count >= kAutoSwitchFreqMinChars
                        && otherLetters.count >= kAutoSwitchFreqMinChars
                        && curLetters.count >= 1 {
                // ── 3. General frequency / vowel fallback ────
                if curHasCompletions || !otherHasCompletions {
                    decision = "keep(prefix)"
                } else {
                    let vowelAdvantage = otherVowelRatio - curVowelRatio
                    let shouldSwitch =
                        (freqRatio >= kFreqRatioThreshold)
                        || (curVowelRatio < 0.12 && otherVowelRatio > 0.12)
                        || (vowelAdvantage > 0.20 && freqRatio > 1.15)

                    if shouldSwitch {
                        decision = "SWITCH(freq)"
                        score = freqRatio
                    }
                }
            }

            if score > bestScore {
                bestScore = score
                bestID = otherID
            }

            trace.append(String(
                format: "  -> %@ word=\"%@\" valid=%@ native=%.2f "
                    + "freq=%.2f vowels=%.2f/%.2f %@",
                otherID, String(otherChars), validText(otherValid),
                nativeRatio, freqRatio, curVowelRatio, otherVowelRatio,
                decision))
        }

        return Decision(targetID: bestID,
                        trace: trace.joined(separator: "\n"))
    }

    /// Public helper: does the source language dictionary know this word?
    static func isKnownWord(_ text: String, script: LayoutScript) -> Bool {
        let letters = Array(text.lowercased()).filter { $0.isLetter }
        return isValidWord(letters, script: script) == true
    }

    // ── Private helpers ──────────────────────────────────────

    /// Evaluate validity and completion status on the full token
    /// WITHOUT blindly stripping punctuation-letter keys.
    private static func evaluateSourceToken(
        _ chars: [Character],
        script: LayoutScript,
        atBoundary: Bool
    ) -> (valid: Bool?, hasCompletions: Bool) {
        switch script {
        case .latin:
            if chars.allSatisfy({ $0.isLatinLetter }) {
                let valid = isValidWord(chars, script: .latin)
                let comp = (atBoundary || valid != false)
                    ? false
                    : hasCompletions(chars, script: .latin)
                return (valid, comp)
            }

            if isValidEnglishContraction(chars) {
                let word = String(chars).lowercased()
                return (spellChecker.isValidWord(word, language: "en"), false)
            }

            if isBalancedQuotedToken(chars, isNativeLetter: { $0.isLatinLetter }, language: "en") {
                return (true, false)
            }

            if let stem = trailingOnlyStem(
                chars,
                isNativeLetter: { $0.isLatinLetter },
                allowedTrailing: latinTrailingSentencePunct
            ), stem.count >= 2 {
                return (isValidWord(stem, script: .latin), false)
            }

            return (false, false)

        case .cyrillic:
            if chars.allSatisfy({ $0.isCyrillicLetter }) {
                let valid = isValidWord(chars, script: .cyrillic)
                let comp = (atBoundary || valid != false)
                    ? false
                    : hasCompletions(chars, script: .cyrillic)
                return (valid, comp)
            }

            if let stem = trailingOnlyStem(
                chars,
                isNativeLetter: { $0.isCyrillicLetter },
                allowedTrailing: cyrillicTrailingSentencePunct
            ), stem.count >= 2 {
                return (isValidWord(stem, script: .cyrillic), false)
            }

            return (false, false)

        case .other:
            return (nil, false)
        }
    }

    /// True for tokens like `don't`, `it's`, `I'm` (starts and ends
    /// with a Latin letter, with only internal apostrophes surrounded
    /// by Latin letters).
    private static func isValidEnglishContraction(
        _ chars: [Character]
    ) -> Bool {
        guard chars.count >= 3,
              chars.first?.isLatinLetter == true,
              chars.last?.isLatinLetter == true else { return false }

        var apostropheCount = 0
        for (idx, ch) in chars.enumerated() {
            if ch.isLatinLetter { continue }
            if ch == "'" {
                apostropheCount += 1
                if idx == 0 || idx == chars.count - 1 { return false }
                if !chars[idx - 1].isLatinLetter
                    || !chars[idx + 1].isLatinLetter {
                    return false
                }
                continue
            }
            return false
        }
        return apostropheCount > 0
    }

    /// If `chars` consists strictly of a non-empty native-letter stem
    /// followed by one or more allowed trailing sentence-punctuation
    /// marks, returns the stem. Returns `nil` if there is any leading
    /// or internal punctuation or any disallowed trailing symbol.
    private static func trailingOnlyStem(
        _ chars: [Character],
        isNativeLetter: (Character) -> Bool,
        allowedTrailing: Set<Character>
    ) -> [Character]? {
        var end = chars.count
        while end > 0 && allowedTrailing.contains(chars[end - 1]) {
            end -= 1
        }
        guard end > 0 && end < chars.count else { return nil }
        let stem = Array(chars[0..<end])
        guard stem.allSatisfy(isNativeLetter) else { return nil }
        return stem
    }

    /// True for tokens like `"hi"`, `'x'`, `"hello"` where matching
    /// quotes wrap a valid word or single letter in the source language.
    private static func isBalancedQuotedToken(
        _ chars: [Character],
        isNativeLetter: (Character) -> Bool,
        language: String
    ) -> Bool {
        guard chars.count >= 3,
              let first = chars.first,
              let last = chars.last,
              first == last,
              first == "\"" || first == "'" else { return false }
        let inner = Array(chars[1..<(chars.count - 1)])
        guard inner.allSatisfy(isNativeLetter) else { return false }
        if inner.count == 1 { return true }
        return spellChecker.isValidWord(String(inner).lowercased(),
                                        language: language)
    }

    /// Fallback for non-dictionary Russian words and abbreviations
    /// typed with EN punctuation-letter keys (e.g. `fr,` → `акб`,
    /// `FR<` → `АКБ`, `;r[` → `жкх`, `:R{` → `ЖКХ`, `[p` → `хз`,
    /// `{P` → `ХЗ`, `[f[f` → `хаха`, `f[f[f` → `ахаха`).
    private static func isNonDictionaryPunctFallback(
        curScript: LayoutScript,
        otherScript: LayoutScript,
        bufferChars: [Character],
        curLettersCount: Int,
        otherLetters: [Character],
        nativeRatio: Double,
        curVowelRatio: Double,
        otherVowelRatio: Double,
        freqRatio: Double,
        atBoundary: Bool
    ) -> Bool {
        guard curScript == .latin && otherScript == .cyrillic else {
            return false
        }
        guard otherLetters.count == bufferChars.count,
              nativeRatio == 1.0 else {
            return false
        }
        guard curLettersCount >= 1,
              curLettersCount < bufferChars.count else {
            return false
        }
        // Structural code / math guards.
        if bufferChars.contains(".") {
            return false
        }
        if bufferChars.contains("[") && bufferChars.contains("]") {
            return false
        }
        if bufferChars.contains("{") && bufferChars.contains("}") {
            return false
        }
        if bufferChars.contains("<") && bufferChars.contains(">") {
            return false
        }
        // 3-char comparison like a<b or x>y.
        if bufferChars.count == 3,
           bufferChars[0].isLatinLetter,
           bufferChars[2].isLatinLetter,
           bufferChars[1] == "<" || bufferChars[1] == ">" {
            return false
        }
        let lowerOther = otherLetters.map {
            Character(String($0).lowercased())
        }
        guard Set(lowerOther).count >= 2 else {
            return false
        }
        if let first = lowerOther.first, implausibleRuStarts.contains(first) {
            return false
        }
        if let last = lowerOther.last, last == "ъ" {
            return false
        }

        // Case A: 2-char token with a leading strong punctuation-letter
        // key at a boundary (e.g. [p → хз, {P → ХЗ). Never converts
        // trailing punctuation on 1-letter tokens (a,, d,, x:) or
        // forbidden English/math letters (a, I, x, y).
        if bufferChars.count == 2 {
            guard atBoundary, curLettersCount == 1 else { return false }
            let first = bufferChars[0]
            let second = bufferChars[1]
            return strongPunctKeys.contains(first)
                && second.isLatinLetter
                && !SingleLetterRules.forbidden.contains(second)
        }

        // Trailing-only non-letter stem guard:
        // - If the stem before trailing punctuation is a valid EN word
        //   (hello<, Map<, List<), keep it untouched.
        // - If the only punctuation is trailing :, ;, ', " (YAML/code
        //   labels like cfg:, cmd:, cfg;), skip the non-dictionary
        //   fallback (real RU words like нож/алоэ still match via spell).
        if let stem = trailingOnlyStem(
            bufferChars,
            isNativeLetter: { $0.isLatinLetter },
            allowedTrailing: InputSourceManager.enLetterPunctuationChars
        ), stem.count >= 2 {
            if isValidWord(stem, script: .latin) == true {
                return false
            }
            let trailing = bufferChars.dropFirst(stem.count)
            let codeOrQuoteTrailing: Set<Character> = [":", ";", "'", "\""]
            if trailing.allSatisfy({ codeOrQuoteTrailing.contains($0) }) {
                return false
            }
        }

        // Case B: 3+ char vowel-bearing Russian word / abbreviation
        // (fr, → акб, FR< → АКБ, [f[f → хаха, f[f[f → ахаха).
        if curVowelRatio < 0.05
            && otherVowelRatio >= 0.25
            && otherVowelRatio <= 0.80
            && freqRatio >= kPunctFallbackFreqRatioThreshold {
            return true
        }

        // Case C: 3+ char consonant-only Russian abbreviation with a
        // leading or internal strong punctuation-letter key (;r[ → жкх,
        // :R{ → ЖКХ). Trailing-only [ / { (arr[, buf[, fn{) stay untouched.
        if curVowelRatio == 0.0 {
            let hasLeadingOrInternalStrongKey = bufferChars
                .dropLast()
                .contains { strongPunctKeys.contains($0) }
            if hasLeadingOrInternalStrongKey {
                return true
            }
        }

        return false
    }

    private static func frequencyScore(_ chars: [Character],
                                       script: LayoutScript) -> Double {
        let table: [Character: Double]
        switch script {
        case .latin:    table = enFreq
        case .cyrillic: table = ruFreq
        case .other:    return Double(chars.count) * 30
        }
        return chars.reduce(0.0) { sum, ch in
            let low = Character(String(ch).lowercased())
            return sum + (table[low] ?? 1.0)
        }
    }

    private static func vowelRatio(_ chars: [Character],
                                   script: LayoutScript) -> Double {
        guard !chars.isEmpty else { return 0 }
        let count: Int
        switch script {
        case .latin:
            count = chars.filter { $0.isEnglishVowel }.count
        case .cyrillic:
            count = chars.filter { $0.isRussianVowel }.count
        case .other:
            return 0.30
        }
        return Double(count) / Double(chars.count)
    }

    private static func scriptMatchRatio(_ chars: [Character],
                                         script: LayoutScript) -> Double {
        guard !chars.isEmpty else { return 0 }
        let count: Int
        switch script {
        case .latin:
            count = chars.filter { $0.isLatinLetter }.count
        case .cyrillic:
            count = chars.filter { $0.isCyrillicLetter }.count
        case .other:
            return 0.50
        }
        return Double(count) / Double(chars.count)
    }

    private static func isValidWord(_ letters: [Character],
                                    script: LayoutScript) -> Bool? {
        guard letters.count >= 2 else { return nil }
        let word = String(letters).lowercased()
        switch script {
        case .latin:
            guard letters.allSatisfy({ $0.isLatinLetter }) else {
                return false
            }
            return spellChecker.isValidWord(word, language: "en")
        case .cyrillic:
            guard letters.allSatisfy({ $0.isCyrillicLetter }) else {
                return false
            }
            return spellChecker.isValidWord(word, language: "ru")
        case .other:
            return nil
        }
    }

    private static func hasCompletions(_ letters: [Character],
                                       script: LayoutScript) -> Bool {
        guard !letters.isEmpty else { return false }
        let word = String(letters).lowercased()
        let language: String
        switch script {
        case .latin:    language = "en"
        case .cyrillic: language = "ru"
        case .other:    return false
        }
        return spellChecker.hasCompletions(word, language: language)
    }

    private static func validText(_ value: Bool?) -> String {
        switch value {
        case .some(true):  return "ok"
        case .some(false): return "bad"
        case .none:        return "?"
        }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - SingleLetterRules
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Context-sensitive conversion rules for frequent single-letter
/// Russian words accidentally typed on the EN layout.
enum SingleLetterRules {
    static let enToRu: [Character: Character] = [
        "z": "я", "Z": "Я",
        "b": "и", "B": "И",
        "d": "в", "D": "В",
        "c": "с", "C": "С",
        "r": "к", "R": "К",
        "e": "у", "E": "У",
        "j": "о", "J": "О",
    ]

    /// English single-letter words and common math variables that
    /// must never be converted automatically.
    static let forbidden: Set<Character> = [
        "a", "A", "i", "I", "x", "X", "y", "Y"
    ]

    static let mathCodeChars: Set<Character> = [
        "=", "+", "-", "*", "/", "(", ")", "<", ">", "."
    ]

    private static let nonDotMathCodeChars: Set<Character> = [
        "=", "+", "-", "*", "/", "(", ")", "<", ">"
    ]

    private static let strictMathCodeChars: Set<Character> = [
        "=", "+", "-", "*", "/", "(", ")"
    ]

    private static let trailingContextPunct: Set<Character> = [
        ",", "!", "?", ":", ";"
    ]

    enum ContextTokenKind: Equatable {
        case cyrillic
        case latin
        case mathOrDigit
        case other
    }

    static func classifyContextToken(_ token: String) -> ContextTokenKind {
        if token.contains(where: { $0.isNumber }) {
            return .mathOrDigit
        }
        if token.contains(where: { strictMathCodeChars.contains($0) }) {
            return .mathOrDigit
        }
        if token.contains("<") || token.contains(">") {
            let chars = Array(token)
            let hasBalanced = chars.contains("<") && chars.contains(">")
            let isTrailingOnly: Bool
            if !hasBalanced,
               let last = chars.last,
               last == "<" || last == ">" {
                let stem = chars.dropLast()
                isTrailingOnly = stem.count >= 2
                    && stem.allSatisfy({ $0.isLatinLetter || $0.isCyrillicLetter })
            } else {
                isTrailingOnly = false
            }
            if !isTrailingOnly {
                return .mathOrDigit
            }
            let stem = chars.dropLast()
            if stem.allSatisfy({ $0.isCyrillicLetter }) { return .cyrillic }
            if stem.allSatisfy({ $0.isLatinLetter }) { return .latin }
            return .other
        }
        if token.contains(".") {
            let chars = Array(token)
            if chars.last == ".",
               chars.filter({ $0 == "." }).count == 1 {
                let stem = chars.dropLast()
                if stem.count >= 2 && stem.allSatisfy({ $0.isCyrillicLetter }) {
                    return .cyrillic
                }
            }
            return .mathOrDigit
        }

        var trimmed = Substring(token)
        while let last = trimmed.last, trailingContextPunct.contains(last) {
            trimmed = trimmed.dropLast()
        }
        guard !trimmed.isEmpty else { return .other }

        if trimmed.allSatisfy({ $0.isCyrillicLetter }) {
            return .cyrillic
        }
        if trimmed.allSatisfy({ $0.isLatinLetter }) {
            return .latin
        }
        return .other
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - WordExceptionStore
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Persists manual and auto-learned word exceptions while preventing
/// mixed-script or unconverted-punctuation tokens from poisoning the list.
final class WordExceptionStore {

    static let wordsKey = "WordExceptions"
    static let autoWordsKey = "AutoWordExceptions"
    static let learningKey = "WordExceptionLearning"

    private let defaults: UserDefaults
    private let now: () -> Date

    private(set) var wordExceptions: Set<String> = []
    private(set) var autoExceptions: Set<String> = []
    private(set) var learnedCorrectionCounts: [String: Int] = [:]

    private struct LastManualCorrection {
        let source: String
        let target: String
        let key: String
        let timestamp: Date
    }

    private var lastManualCorrection: LastManualCorrection?

    private static let forbiddenAutoExceptionChars: Set<Character> = [
        "[", "]", "{", "}", ";", ":", "'", "\"", ",", "<", ".", ">", "`", "~"
    ]

    private static let enLayoutPunctChars: Set<Character> = [
        "[", "]", "{", "}", ";", ":", "'", "\"", "`", "~"
    ]

    private static let legacyAlwaysBadChars: Set<Character> = [
        "[", "]", "{", "}", ";", "`", "~"
    ]

    private static let legacyCyrillicBadChars: Set<Character> = [
        "'", "\"", ",", "."
    ]

    var log: (String) -> Void = { _ in }

    init(defaults: UserDefaults = .standard,
         now: @escaping () -> Date = { Date() }) {
        self.defaults = defaults
        self.now = now
        load()
    }

    var sortedWords: [String] {
        wordExceptions.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    var autoCount: Int {
        autoExceptions.intersection(wordExceptions).count
    }

    var hasAutoOrLearningData: Bool {
        !autoExceptions.isEmpty || !learnedCorrectionCounts.isEmpty
    }

    func isAutoLearned(_ word: String) -> Bool {
        autoExceptions.contains(word.lowercased())
    }

    func contains(_ word: String) -> Bool {
        wordExceptions.contains(word.lowercased())
    }

    // ── Validation ──────────────────────────────────────────

    /// Strict validation for targets eligible for auto-learning.
    static func isValidAutoException(_ raw: String) -> Bool {
        let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !word.isEmpty,
              !word.contains(where: { $0.isWhitespace }) else {
            return false
        }
        guard !word.contains(where: {
            forbiddenAutoExceptionChars.contains($0)
        }) else {
            return false
        }

        let chars = Array(word)
        let letterCount = chars.filter { $0.isLetter }.count
        guard letterCount >= 2 else { return false }

        let hasCyr = chars.contains { $0.isCyrillicLetter }
        let hasLat = chars.contains { $0.isLatinLetter }
        guard hasCyr != hasLat else { return false }

        let isScriptLetter: (Character) -> Bool = hasCyr
            ? { $0.isCyrillicLetter }
            : { $0.isLatinLetter }

        for (idx, ch) in chars.enumerated() {
            if isScriptLetter(ch) { continue }
            if ch == "-" {
                guard idx > 0, idx < chars.count - 1,
                      isScriptLetter(chars[idx - 1]),
                      isScriptLetter(chars[idx + 1]) else {
                    return false
                }
                continue
            }
            return false
        }
        return true
    }

    /// Reject corrupted source tokens (mixed script or Cyrillic paired
    /// with EN layout punctuation like `[а[а`).
    static func isValidLearningSource(_ raw: String) -> Bool {
        let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard word.count >= 2,
              !word.contains(where: { $0.isWhitespace }) else {
            return false
        }

        let hasCyr = word.contains { $0.isCyrillicLetter }
        let hasLat = word.contains { $0.isLatinLetter }
        if hasCyr && hasLat { return false }
        if hasCyr && word.contains(where: { enLayoutPunctChars.contains($0) }) {
            return false
        }
        return true
    }

    /// Detects poisoned legacy entries previously saved into UserDefaults.
    static func isCorruptedLegacyException(_ word: String) -> Bool {
        let lower = word.lowercased()
        let hasCyr = lower.contains { $0.isCyrillicLetter }
        let hasLat = lower.contains { $0.isLatinLetter }
        if hasCyr && hasLat { return true }
        if lower.contains(where: { legacyAlwaysBadChars.contains($0) }) {
            return true
        }
        if hasCyr && lower.contains(where: {
            legacyCyrillicBadChars.contains($0)
        }) {
            return true
        }
        return false
    }

    /// Strip only whitespace/newlines and trailing `!`/`?` without
    /// ever stripping punctuation-letter characters (`[`, `]`, `;`, `'`,
    /// `,`, `.`, `` ` ``).
    private static func trimLearningToken(_ raw: String) -> String {
        var s = Substring(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        while let last = s.last, last == "!" || last == "?" {
            s = s.dropLast()
        }
        return String(s).lowercased()
    }

    /// True when two same-length tokens describe the same key sequence
    /// in two layouts (no edge stripping of punctuation-letter keys).
    static func layoutsAgree(_ src: String, _ dst: String) -> Bool {
        guard src.count == dst.count else { return false }
        for (a, b) in zip(src, dst) {
            if a.isLetter && b.isLetter { continue }
            if a.isLetter != b.isLetter { continue }
            if a == b { continue }
            return false
        }
        return true
    }

    // ── Persistence ─────────────────────────────────────────

    func load() {
        let storedWords = defaults.stringArray(forKey: Self.wordsKey) ?? []
        let storedAuto = defaults.stringArray(forKey: Self.autoWordsKey) ?? []
        let storedCounts = (defaults.dictionary(forKey: Self.learningKey)
            as? [String: Int]) ?? defaults.dictionary(forKey: Self.learningKey)?
            .compactMapValues { $0 as? Int } ?? [:]

        var changed = false

        var loadedWords = Set(storedWords.map { $0.lowercased() }
            .filter { !$0.isEmpty })
        var loadedAuto = Set(storedAuto.map { $0.lowercased() }
            .filter { !$0.isEmpty })

        // Remove any auto-exceptions that fail strict validation.
        let badAuto = loadedAuto.filter { !Self.isValidAutoException($0) }
        if !badAuto.isEmpty {
            loadedAuto.subtract(badAuto)
            loadedWords.subtract(badAuto)
            changed = true
        }

        // Remove corrupted legacy entries from wordExceptions.
        let badLegacy = loadedWords.filter { Self.isCorruptedLegacyException($0) }
        if !badLegacy.isEmpty {
            loadedWords.subtract(badLegacy)
            loadedAuto.subtract(badLegacy)
            changed = true
        }

        // Keep autoExceptions a subset of wordExceptions.
        let orphanAuto = loadedAuto.subtracting(loadedWords)
        if !orphanAuto.isEmpty {
            loadedAuto.subtract(orphanAuto)
            changed = true
        }

        // Clean learning counters containing invalid source or target.
        var loadedCounts: [String: Int] = [:]
        for (key, value) in storedCounts {
            let parts = key.components(separatedBy: "→")
            guard parts.count == 2,
                  value > 0,
                  Self.isValidLearningSource(parts[0]),
                  Self.isValidAutoException(parts[1]) else {
                changed = true
                continue
            }
            loadedCounts[key] = value
        }

        wordExceptions = loadedWords
        autoExceptions = loadedAuto
        learnedCorrectionCounts = loadedCounts

        if changed {
            persistAll()
        }
    }

    private func persistWords() {
        defaults.set(wordExceptions.sorted(), forKey: Self.wordsKey)
    }

    private func persistAuto() {
        defaults.set(autoExceptions.sorted(), forKey: Self.autoWordsKey)
    }

    private func persistLearningCounts() {
        defaults.set(learnedCorrectionCounts, forKey: Self.learningKey)
    }

    private func persistAll() {
        persistWords()
        persistAuto()
        persistLearningCounts()
    }

    // ── Learning ────────────────────────────────────────────

    /// Learn a manual double-Shift correction. Returns `true` if a
    /// word was newly promoted to the exception list.
    @discardableResult
    func recordManualCorrection(from source: String,
                                to target: String) -> Bool {
        let srcWord = Self.trimLearningToken(source)
        let dstWord = Self.trimLearningToken(target)

        guard !srcWord.isEmpty, !dstWord.isEmpty,
              !srcWord.contains(where: { $0.isWhitespace }),
              !dstWord.contains(where: { $0.isWhitespace }) else {
            return false
        }

        let currentTime = now()

        // Immediate toggle-back cancels the previous increment.
        if let last = lastManualCorrection,
           currentTime.timeIntervalSince(last.timestamp)
               <= kManualUndoWindowSeconds,
           srcWord == last.target,
           dstWord == last.source {
            let updated = (learnedCorrectionCounts[last.key] ?? 0) - 1
            if updated <= 0 {
                learnedCorrectionCounts.removeValue(forKey: last.key)
            } else {
                learnedCorrectionCounts[last.key] = updated
            }
            lastManualCorrection = nil
            persistLearningCounts()
            log("WORD-LEARN undo=\(last.key) count=\(max(0, updated))")
            return false
        }

        guard Self.isValidLearningSource(srcWord),
              Self.isValidAutoException(dstWord),
              srcWord != dstWord,
              Self.layoutsAgree(srcWord, dstWord) else {
            return false
        }

        guard !wordExceptions.contains(srcWord),
              !wordExceptions.contains(dstWord) else {
            return false
        }

        let key = "\(srcWord)→\(dstWord)"
        let count = (learnedCorrectionCounts[key] ?? 0) + 1
        learnedCorrectionCounts[key] = count
        lastManualCorrection = LastManualCorrection(
            source: srcWord,
            target: dstWord,
            key: key,
            timestamp: currentTime
        )
        persistLearningCounts()
        log("WORD-LEARN \(key) count=\(count)")

        guard count >= kAutoLearnThreshold else { return false }

        wordExceptions.insert(dstWord)
        autoExceptions.insert(dstWord)
        learnedCorrectionCounts.removeValue(forKey: key)
        lastManualCorrection = nil
        persistAll()
        log("WORD-LEARN added=\(dstWord)")
        return true
    }

    // ── CRUD ────────────────────────────────────────────────

    @discardableResult
    func addManual(_ raw: String) -> Bool {
        let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !word.isEmpty,
              !word.contains(where: { $0.isWhitespace }) else {
            return false
        }
        wordExceptions.insert(word)
        autoExceptions.remove(word)
        persistWords()
        persistAuto()
        return true
    }

    func remove(words: [String]) {
        let lowered = Set(words.map { $0.lowercased() })
        guard !lowered.isEmpty else { return }
        wordExceptions.subtract(lowered)
        autoExceptions.subtract(lowered)
        persistWords()
        persistAuto()
    }

    func clearAutoExceptions() {
        wordExceptions.subtract(autoExceptions)
        autoExceptions.removeAll()
        learnedCorrectionCounts.removeAll()
        lastManualCorrection = nil
        persistAll()
    }

    func clearAll() {
        wordExceptions.removeAll()
        autoExceptions.removeAll()
        learnedCorrectionCounts.removeAll()
        lastManualCorrection = nil
        persistAll()
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - TypingEngine
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Unified, testable typing state machine handling tokenization,
/// auto-switch, boundary switch, word exceptions, single-letter
/// context rules, and Double-Shift last-token conversion.
final class TypingEngine {

    enum TypingAction: Equatable {
        case passThrough
        case replace(deleteCount: Int,
                     insertText: String,
                     targetSourceID: String?)
    }

    struct DoubleShiftTokenResult: Equatable {
        let trailingSpaces: Int
        let deleteCount: Int
        let insertText: String
        let srcID: String
        let dstID: String
        let originalText: String
        let convertedText: String
        let isExceptionUndo: Bool
        let addedAutoException: Bool
    }

    struct ExceptionUndoRecord: Equatable {
        let original: String
        let converted: String
        let boundary: Character
        let sourceID: String
        let targetID: String
    }

    let inputManager: InputSourceManager
    let exceptions: WordExceptionStore

    var autoSwitchEnabled: Bool = true
    var selectLayout: (String) -> Bool
    var log: (String) -> Void = { _ in }

    private(set) var wordBuffer: [KeyStroke] = []
    private(set) var alreadySwitchedThisWord = false
    /// Target layout chosen by mid-word auto-switch for the current
    /// word. Remaining token keystrokes in this word are mapped directly
    /// into this layout and injected as Unicode so async TIS/app switch
    /// lag can never leak a raw key like `[` into `возду[`.
    private(set) var activeWordTargetID: String?
    private(set) var typedRun: [TypedChar] = []
    private(set) var pendingExceptionUndo: ExceptionUndoRecord?
    var lastSwitch: SwitchRecord?

    init(inputManager: InputSourceManager,
         exceptions: WordExceptionStore,
         selectLayout: ((String) -> Bool)? = nil) {
        self.inputManager = inputManager
        self.exceptions = exceptions
        if let selectLayout {
            self.selectLayout = selectLayout
        } else {
            self.selectLayout = { id in inputManager.selectByID(id) }
        }
    }

    // ── Key handling ────────────────────────────────────────

    func handleKey(keyCode: UInt16,
                   character ch: Character,
                   shifted: Bool,
                   uppercase: Bool? = nil,
                   currentSourceID: String) -> TypingAction {
        let actualUpper = uppercase ?? (ch.isLetter ? ch.isUppercase : shifted)

        let effectiveSourceID = activeWordTargetID ?? currentSourceID
        let belongsToToken = ch.isLetter ||
            (!ch.isWhitespace &&
             (inputManager.isTokenPunctuationKey(keyCode: keyCode,
                                                 shifted: shifted,
                                                 character: ch,
                                                 currentSourceID: effectiveSourceID)
              || (activeWordTargetID != nil
                  && inputManager.script(forSourceID: currentSourceID) == .latin
                  && InputSourceManager.enLetterPunctuationChars.contains(ch))))

        if belongsToToken {
            // Post-switch follow-through: guarantee that trailing
            // keystrokes in an auto-switched word (e.g. `[` in `djple[`
            // or `{` in `DJPLE{`) land in the target layout even while
            // macOS/the focused app is still switching input sources.
            if alreadySwitchedThisWord, let targetID = activeWordTargetID {
                let mappedChar: Character
                if let base = inputManager.character(
                    forKeyCode: keyCode,
                    shifted: shifted,
                    inSourceID: targetID
                ) {
                    if ch.isLetter && base.isLetter {
                        let s = String(base)
                        mappedChar = (actualUpper ? s.uppercased() : s.lowercased()).first ?? base
                    } else {
                        mappedChar = base
                    }
                } else {
                    mappedChar = inputManager.translateTokenCharacter(
                        ch, from: currentSourceID, to: targetID
                    )
                }
                let mappedUpper = mappedChar.isLetter ? mappedChar.isUppercase : shifted
                noteTypedCharacter(mappedChar,
                                   sourceID: targetID,
                                   keyCode: keyCode,
                                   shifted: shifted,
                                   uppercase: mappedUpper)
                wordBuffer.append(KeyStroke(keyCode: keyCode,
                                            character: mappedChar,
                                            shifted: shifted,
                                            uppercase: mappedUpper))
                log("AUTO-FOLLOW \(currentSourceID) -> \(targetID) kc=\(keyCode) -> "
                    + String(reflecting: String(mappedChar)))
                return .replace(deleteCount: 0,
                                insertText: String(mappedChar),
                                targetSourceID: nil)
            }

            noteTypedCharacter(ch,
                               sourceID: currentSourceID,
                               keyCode: keyCode,
                               shifted: shifted,
                               uppercase: actualUpper)
            wordBuffer.append(KeyStroke(keyCode: keyCode,
                                        character: ch,
                                        shifted: shifted,
                                        uppercase: actualUpper))

            if !alreadySwitchedThisWord {
                let midAction = checkAutoSwitch(currentSourceID: currentSourceID)
                if midAction != .passThrough {
                    return midAction
                }

                // Retroactive single-letter EN→RU chain when user
                // continues typing a valid Cyrillic word.
                if autoSwitchEnabled,
                   wordBuffer.count >= 2,
                   wordBuffer.allSatisfy({ $0.character.isCyrillicLetter }),
                   let curScript = effectiveScript(for: wordBuffer,
                                                   sourceID: currentSourceID),
                   curScript == .cyrillic {
                    let word = String(wordBuffer.map { $0.character })
                    if LanguageHeuristics.isKnownWord(word, script: .cyrillic) {
                        let wordStart = typedRun.count - wordBuffer.count
                        if let chain = retroactiveSingleLetterChain(
                            before: wordStart,
                            ruSourceID: currentSourceID
                        ) {
                            let deleteCount = chain.length + wordBuffer.count - 1
                            let insertText = chain.text + word
                            let wordTyped = wordBuffer.map {
                                TypedChar(character: $0.character,
                                          sourceID: currentSourceID,
                                          keyCode: $0.keyCode,
                                          shifted: $0.shifted,
                                          uppercase: $0.uppercase)
                            }
                            typedRun.replaceSubrange(
                                chain.start..<typedRun.count,
                                with: chain.typedChars + wordTyped
                            )
                            alreadySwitchedThisWord = true
                            log("SINGLE-LETTER retroactive mid-word="
                                + String(reflecting: insertText))
                            return .replace(deleteCount: deleteCount,
                                            insertText: insertText,
                                            targetSourceID: nil)
                        }
                    }
                }
            }
            return .passThrough
        }

        // Real boundary: whitespace, digit, or non-letter-key symbol.
        if !wordBuffer.isEmpty && !alreadySwitchedThisWord && !ch.isNumber {
            let action = finalizeWordAtBoundary(
                boundary: ch,
                keyCode: keyCode,
                shifted: shifted,
                currentSourceID: currentSourceID
            )
            if action != .passThrough {
                return action
            }
        }

        noteTypedCharacter(ch,
                           sourceID: currentSourceID,
                           keyCode: keyCode,
                           shifted: shifted,
                           uppercase: actualUpper)
        resetWordBuffer()
        return .passThrough
    }

    func handleBackspace(optionPressed: Bool) {
        if optionPressed {
            clearAll()
            return
        }
        if !typedRun.isEmpty {
            typedRun.removeLast()
        }
        if !wordBuffer.isEmpty && !alreadySwitchedThisWord {
            wordBuffer.removeLast()
        } else {
            resetWordBuffer()
        }
    }

    func handleHardBoundary() {
        clearAll()
    }

    func noteSingleShift(from prevID: String?, to newID: String?) {
        if let p = prevID, let n = newID {
            lastSwitch = SwitchRecord(previousSourceID: p,
                                      newSourceID: n,
                                      timestamp: Date())
        }
        resetWordBuffer()
    }

    func setTypedRun(_ text: String, sourceID: String?) {
        typedRun = text.map {
            TypedChar(character: $0,
                      sourceID: sourceID,
                      keyCode: 0,
                      shifted: false)
        }
        pendingExceptionUndo = nil
    }

    func clearPendingExceptionUndo() {
        pendingExceptionUndo = nil
    }

    func clearAll() {
        typedRun.removeAll()
        pendingExceptionUndo = nil
        resetWordBuffer()
    }

    func resetWordBuffer() {
        wordBuffer.removeAll()
        alreadySwitchedThisWord = false
        activeWordTargetID = nil
    }

    // ── Double-Shift last token ─────────────────────────────

    func doubleShiftLastToken(
        fallbackSourceID: String?
    ) -> DoubleShiftTokenResult? {
        // 0. Undo a word-exception conversion right after it fired.
        if let undo = pendingExceptionUndo {
            let suffix = Array(undo.converted) + [undo.boundary]
            if typedRun.count >= suffix.count,
               String(typedRun.suffix(suffix.count).map { $0.character })
                   == String(suffix) {
                let restored = undo.original + String(undo.boundary)
                let replacement = restored.map {
                    TypedChar(character: $0,
                              sourceID: undo.sourceID,
                              keyCode: 0,
                              shifted: false)
                }
                typedRun.removeLast(suffix.count)
                typedRun.append(contentsOf: replacement)
                lastSwitch = SwitchRecord(previousSourceID: undo.targetID,
                                          newSourceID: undo.sourceID,
                                          timestamp: Date())
                pendingExceptionUndo = nil
                resetWordBuffer()
                return DoubleShiftTokenResult(
                    trailingSpaces: 0,
                    deleteCount: suffix.count,
                    insertText: restored,
                    srcID: undo.targetID,
                    dstID: undo.sourceID,
                    originalText: String(suffix),
                    convertedText: restored,
                    isExceptionUndo: true,
                    addedAutoException: false
                )
            }
            pendingExceptionUndo = nil
        }

        guard let range = lastTokenRange() else { return nil }
        let token = Array(typedRun[range])
        guard !token.isEmpty else { return nil }

        let tokenText = String(token.map { $0.character })
        let tokenSourceID = token.last?.sourceID ?? fallbackSourceID
        guard let pair = inputManager.conversionPair(
            for: tokenText,
            preferredSourceID: tokenSourceID
        ) else {
            return nil
        }

        let convertedTyped = inputManager.convertTypedToken(
            token, from: pair.src, to: pair.dst
        )
        let convertedText = String(convertedTyped.map { $0.character })
        let addedAuto = exceptions.recordManualCorrection(
            from: tokenText, to: convertedText
        )

        let trailingSpaces = typedRun.count - range.upperBound
        typedRun.replaceSubrange(range, with: convertedTyped)
        lastSwitch = SwitchRecord(previousSourceID: pair.src,
                                  newSourceID: pair.dst,
                                  timestamp: Date())
        resetWordBuffer()

        return DoubleShiftTokenResult(
            trailingSpaces: trailingSpaces,
            deleteCount: token.count,
            insertText: convertedText,
            srcID: pair.src,
            dstID: pair.dst,
            originalText: tokenText,
            convertedText: convertedText,
            isExceptionUndo: false,
            addedAutoException: addedAuto
        )
    }

    /// Convert a token by physical key position without skipping
    /// leading, internal, or trailing punctuation-letter keys.
    func correctedToken(_ strokes: [KeyStroke],
                        from srcID: String? = nil,
                        to targetID: String) -> String {
        String(strokes.map { stroke in
            if stroke.keyCode != 0,
               let mapped = targetCharacter(for: stroke, in: targetID) {
                return mapped
            }
            if let sourceID = srcID ?? inputManager.currentSourceID() {
                return inputManager.translateTokenCharacter(
                    stroke.character, from: sourceID, to: targetID
                )
            }
            return stroke.character
        })
    }

    // ── Private: auto-switch & boundary switch ──────────────

    private func checkAutoSwitch(currentSourceID curID: String) -> TypingAction {
        guard autoSwitchEnabled else { return .passThrough }
        if suppressAutoSwitchForWordExceptions(wordBuffer,
                                               currentSourceID: curID) {
            return .passThrough
        }

        guard let decision = LanguageHeuristics.suggestedLayout(
            buffer: wordBuffer,
            currentSourceID: curID,
            mgr: inputManager
        ) else { return .passThrough }

        log(decision.trace)

        guard let targetID = decision.targetID,
              targetID != curID else { return .passThrough }

        return applyAutoSwitch(from: curID, to: targetID)
    }

    private func applyAutoSwitch(from curID: String,
                                 to targetID: String) -> TypingAction {
        guard !wordBuffer.isEmpty else { return .passThrough }

        let correctedText = correctedToken(wordBuffer, from: curID, to: targetID)
        guard !correctedText.isEmpty else { return .passThrough }

        let originalText = String(wordBuffer.map { $0.character })
        log("AUTO-SWITCH \(curID) -> \(targetID) token="
            + String(reflecting: originalText)
            + " corrected=\(String(reflecting: correctedText))")

        guard selectLayout(targetID) else {
            log("AUTO-SWITCH-FAILED \(curID) -> \(targetID)")
            return .passThrough
        }

        lastSwitch = SwitchRecord(previousSourceID: curID,
                                  newSourceID: targetID,
                                  timestamp: Date())
        alreadySwitchedThisWord = true
        activeWordTargetID = targetID

        let strokes = wordBuffer
        let correctedChars = Array(correctedText)
        let wordStart = typedRun.count - strokes.count

        let chain: RetroactiveChain?
        if wordStart >= 0,
           inputManager.script(forSourceID: targetID) == .cyrillic {
            chain = retroactiveSingleLetterChain(before: wordStart,
                                                 ruSourceID: targetID)
        } else {
            chain = nil
        }

        let deleteCount = (chain?.length ?? 0) + strokes.count - 1
        let insertText = (chain?.text ?? "") + correctedText

        // Update wordBuffer with corrected characters.
        wordBuffer = zip(strokes, correctedChars).map { stroke, ch in
            KeyStroke(keyCode: stroke.keyCode,
                      character: ch,
                      shifted: stroke.shifted,
                      uppercase: ch.isLetter ? ch.isUppercase : stroke.shifted)
        }

        // Keep typedRun in sync.
        if wordStart >= 0,
           String(typedRun.suffix(strokes.count).map { $0.character })
               == originalText {
            let wordReplacement = zip(strokes, correctedChars).map {
                stroke, ch in
                TypedChar(character: ch,
                          sourceID: targetID,
                          keyCode: stroke.keyCode,
                          shifted: stroke.shifted,
                          uppercase: ch.isLetter ? ch.isUppercase : stroke.shifted)
            }
            if let chain {
                typedRun.replaceSubrange(
                    chain.start..<typedRun.count,
                    with: chain.typedChars + wordReplacement
                )
            } else {
                typedRun.replaceSubrange(
                    wordStart..<typedRun.count,
                    with: wordReplacement
                )
            }
        } else {
            typedRun.removeAll()
        }

        log("AUTO-RETYPE token=\(String(reflecting: insertText))")
        return .replace(deleteCount: deleteCount,
                        insertText: insertText,
                        targetSourceID: targetID)
    }

    private func finalizeWordAtBoundary(
        boundary: Character,
        keyCode: UInt16,
        shifted: Bool,
        currentSourceID curID: String
    ) -> TypingAction {
        guard autoSwitchEnabled, !wordBuffer.isEmpty else {
            return .passThrough
        }

        let strokes = wordBuffer
        guard typedRun.count >= strokes.count else { return .passThrough }
        let expected = String(strokes.map { $0.character })
        let tail = typedRun.suffix(strokes.count)
        guard String(tail.map { $0.character }) == expected else {
            log("BOUNDARY skip: token history mismatch")
            return .passThrough
        }

        let wordStart = typedRun.count - strokes.count

        // 1. Word exceptions: keep protected word verbatim.
        if exceptions.contains(expected) {
            log("WORD-EXCEPTION keep=" + String(reflecting: expected))
            return .passThrough
        }

        // 2. Word exceptions: whole-word match without stripping edges.
        if let match = wordExceptionMatch(strokes: strokes,
                                          currentSourceID: curID) {
            log("WORD-EXCEPTION convert="
                + String(reflecting: expected)
                + " -> " + String(reflecting: match.converted)
                + " target=\(match.targetID)")
            return replaceWordAtBoundary(
                strokes: strokes,
                wordStart: wordStart,
                boundary: boundary,
                keyCode: keyCode,
                shifted: shifted,
                currentSourceID: curID,
                targetID: match.targetID,
                corrected: match.converted,
                chain: nil,
                exceptionOriginal: expected
            )
        }

        // 3. Single-letter EN → RU rule (Path A: after Cyrillic context).
        if strokes.count == 1,
           boundary.isWhitespace,
           let stroke = strokes.first,
           !SingleLetterRules.forbidden.contains(stroke.character),
           let ruChar = SingleLetterRules.enToRu[stroke.character],
           inputManager.script(forSourceID: curID) == .latin,
           let ruID = cyrillicTargetID(after: curID),
           wordStart > 0,
           typedRun[wordStart - 1].character.isWhitespace,
           previousTokenKind(before: wordStart) == .cyrillic {
            let corrected = String(ruChar)
            log("SINGLE-LETTER context \(expected) -> \(corrected)")
            return replaceWordAtBoundary(
                strokes: strokes,
                wordStart: wordStart,
                boundary: boundary,
                keyCode: keyCode,
                shifted: shifted,
                currentSourceID: curID,
                targetID: ruID,
                corrected: corrected,
                chain: nil,
                exceptionOriginal: nil
            )
        }

        // 4. Retroactive single-letter check on already-Cyrillic word (Path B).
        if let curScript = effectiveScript(for: strokes, sourceID: curID),
           curScript == .cyrillic,
           strokes.allSatisfy({ $0.character.isCyrillicLetter }),
           (boundary.isWhitespace ||
            [",", ".", "!", "?"].contains(boundary)),
           let chain = retroactiveSingleLetterChain(before: wordStart,
                                                    ruSourceID: curID) {
            log("SINGLE-LETTER retroactive boundary="
                + String(reflecting: chain.text + expected))
            return replaceWordAtBoundary(
                strokes: strokes,
                wordStart: wordStart,
                boundary: boundary,
                keyCode: keyCode,
                shifted: shifted,
                currentSourceID: curID,
                targetID: curID,
                corrected: expected,
                chain: chain,
                exceptionOriginal: nil
            )
        }

        // 5. Heuristic boundary switch.
        guard let decision = LanguageHeuristics.suggestedLayout(
            buffer: strokes,
            currentSourceID: curID,
            mgr: inputManager,
            atBoundary: true
        ) else { return .passThrough }

        log(decision.trace)

        guard let targetID = decision.targetID, targetID != curID else {
            return .passThrough
        }

        let corrected = correctedToken(strokes, from: curID, to: targetID)
        guard !corrected.isEmpty else { return .passThrough }

        let chain: RetroactiveChain?
        if inputManager.script(forSourceID: targetID) == .cyrillic {
            chain = retroactiveSingleLetterChain(before: wordStart,
                                                 ruSourceID: targetID)
        } else {
            chain = nil
        }

        log("BOUNDARY-SWITCH \(curID) -> \(targetID) token="
            + String(reflecting: expected)
            + " corrected=\(String(reflecting: corrected))"
            + " boundary=\(String(reflecting: String(boundary)))")

        return replaceWordAtBoundary(
            strokes: strokes,
            wordStart: wordStart,
            boundary: boundary,
            keyCode: keyCode,
            shifted: shifted,
            currentSourceID: curID,
            targetID: targetID,
            corrected: corrected,
            chain: chain,
            exceptionOriginal: nil
        )
    }

    private func replaceWordAtBoundary(
        strokes: [KeyStroke],
        wordStart: Int,
        boundary: Character,
        keyCode: UInt16,
        shifted: Bool,
        currentSourceID: String,
        targetID: String,
        corrected: String,
        chain: RetroactiveChain?,
        exceptionOriginal: String?
    ) -> TypingAction {
        let switchingLayout = targetID != currentSourceID
        if switchingLayout {
            lastSwitch = SwitchRecord(previousSourceID: currentSourceID,
                                      newSourceID: targetID,
                                      timestamp: Date())
            if !selectLayout(targetID) {
                log("BOUNDARY-SWITCH-FAILED \(currentSourceID) -> \(targetID)")
            }
        }

        let deleteCount = (chain?.length ?? 0) + strokes.count
        let insertText = (chain?.text ?? "") + corrected + String(boundary)

        let correctedChars = Array(corrected)
        let wordReplacement = zip(strokes, correctedChars).map { stroke, ch in
            TypedChar(character: ch,
                      sourceID: targetID,
                      keyCode: stroke.keyCode,
                      shifted: stroke.shifted,
                      uppercase: ch.isLetter ? ch.isUppercase : stroke.shifted)
        }
        let boundaryChar = TypedChar(character: boundary,
                                     sourceID: targetID,
                                     keyCode: keyCode,
                                     shifted: shifted)

        let replaceStart = chain?.start ?? wordStart
        var fullReplacement = chain?.typedChars ?? []
        fullReplacement.append(contentsOf: wordReplacement)
        fullReplacement.append(boundaryChar)
        typedRun.replaceSubrange(replaceStart..<typedRun.count,
                                 with: fullReplacement)

        if let original = exceptionOriginal {
            pendingExceptionUndo = ExceptionUndoRecord(
                original: original,
                converted: corrected,
                boundary: boundary,
                sourceID: currentSourceID,
                targetID: targetID
            )
        } else {
            pendingExceptionUndo = nil
        }

        log("BOUNDARY-RETYPE token=\(String(reflecting: insertText))")
        resetWordBuffer()

        return .replace(deleteCount: deleteCount,
                        insertText: insertText,
                        targetSourceID: switchingLayout ? targetID : nil)
    }

    // ── Private: single-letter context helpers ──────────────

    private struct RetroactiveChain {
        let start: Int
        let length: Int
        let text: String
        let typedChars: [TypedChar]
    }

    private func previousTokenKind(
        before index: Int
    ) -> SingleLetterRules.ContextTokenKind? {
        var end = index
        while end > 0 && typedRun[end - 1].character.isWhitespace {
            end -= 1
        }
        guard end > 0 else { return nil }
        var start = end
        while start > 0 && !typedRun[start - 1].character.isWhitespace {
            start -= 1
        }
        let text = String(typedRun[start..<end].map { $0.character })
        return SingleLetterRules.classifyContextToken(text)
    }

    /// Walks backwards from `wordStart` across whitespace-separated
    /// single-letter EN tokens in `SingleLetterRules.enToRu`.
    /// Aborts if the token immediately preceding the chain is Latin
    /// or math/digits, so code/English expressions are never touched.
    private func retroactiveSingleLetterChain(
        before wordStart: Int,
        ruSourceID: String
    ) -> RetroactiveChain? {
        guard wordStart > 0,
              typedRun[wordStart - 1].character.isWhitespace else {
            return nil
        }

        var cursor = wordStart
        var matchedTokenStart: Int?

        while cursor > 0 {
            var wsEnd = cursor
            while wsEnd > 0 && typedRun[wsEnd - 1].character.isWhitespace {
                wsEnd -= 1
            }
            if wsEnd == 0 {
                // Only whitespace before cursor — stop.
                break
            }

            var tokStart = wsEnd
            while tokStart > 0
                && !typedRun[tokStart - 1].character.isWhitespace {
                tokStart -= 1
            }

            let tokLen = wsEnd - tokStart
            if tokLen == 1 {
                let tc = typedRun[tokStart]
                let isLatinSource: Bool
                if let src = tc.sourceID,
                   let script = inputManager.script(forSourceID: src) {
                    isLatinSource = (script == .latin)
                } else {
                    isLatinSource = tc.character.isLatinLetter
                }

                if isLatinSource,
                   !SingleLetterRules.forbidden.contains(tc.character),
                   SingleLetterRules.enToRu[tc.character] != nil {
                    matchedTokenStart = tokStart
                    cursor = tokStart
                    continue
                }
            }

            // Reached a non-matching token before the chain.
            guard matchedTokenStart != nil else { return nil }
            let tokenText = String(typedRun[tokStart..<wsEnd].map { $0.character })
            let kind = SingleLetterRules.classifyContextToken(tokenText)
            if kind == .latin || kind == .mathOrDigit {
                return nil
            }
            break
        }

        guard let start = matchedTokenStart else { return nil }
        let slice = Array(typedRun[start..<wordStart])
        var text = ""
        var converted: [TypedChar] = []
        for tc in slice {
            if tc.character.isWhitespace {
                text.append(tc.character)
                converted.append(TypedChar(character: tc.character,
                                           sourceID: ruSourceID,
                                           keyCode: tc.keyCode,
                                           shifted: tc.shifted,
                                           uppercase: tc.uppercase))
            } else if let ruChar = SingleLetterRules.enToRu[tc.character] {
                text.append(ruChar)
                converted.append(TypedChar(character: ruChar,
                                           sourceID: ruSourceID,
                                           keyCode: tc.keyCode,
                                           shifted: tc.shifted,
                                           uppercase: ruChar.isUppercase))
            } else {
                return nil
            }
        }
        return RetroactiveChain(start: start,
                                length: slice.count,
                                text: text,
                                typedChars: converted)
    }

    private func cyrillicTargetID(after curID: String) -> String? {
        inputManager.orderedSources().first(where: {
            $0.id != curID && $0.script == .cyrillic
        })?.id
    }

    private func effectiveScript(for strokes: [KeyStroke],
                                 sourceID: String) -> LayoutScript? {
        let letters = strokes.map { $0.character }.filter { $0.isLetter }
        if !letters.isEmpty && letters.allSatisfy({ $0.isCyrillicLetter }) {
            return .cyrillic
        }
        if !letters.isEmpty && letters.allSatisfy({ $0.isLatinLetter }) {
            return .latin
        }
        return inputManager.script(forSourceID: sourceID)
    }

    // ── Private: word exception matching ────────────────────

    private func wordExceptionMatch(
        strokes: [KeyStroke],
        currentSourceID: String
    ) -> (targetID: String, converted: String)? {
        guard !exceptions.wordExceptions.isEmpty else { return nil }

        for source in inputManager.orderedSources() {
            let otherID = source.id
            guard otherID != currentSourceID else { continue }
            let candidate = correctedToken(strokes, from: currentSourceID, to: otherID)
            guard !candidate.isEmpty else { continue }
            if exceptions.contains(candidate) {
                return (otherID, candidate)
            }
        }
        return nil
    }

    private func suppressAutoSwitchForWordExceptions(
        _ strokes: [KeyStroke],
        currentSourceID: String
    ) -> Bool {
        guard !exceptions.wordExceptions.isEmpty, !strokes.isEmpty else {
            return false
        }

        let typed = String(strokes.map { $0.character }).lowercased()
        if exceptions.wordExceptions.contains(typed) { return true }
        if exceptions.wordExceptions.contains(where: { $0.hasPrefix(typed) }) {
            return true
        }

        for source in inputManager.orderedSources()
            where source.id != currentSourceID {
            let candidate = correctedToken(strokes, from: currentSourceID, to: source.id).lowercased()
            guard !candidate.isEmpty else { continue }
            if exceptions.wordExceptions.contains(where: {
                $0.hasPrefix(candidate)
            }) {
                return true
            }
        }
        return false
    }

    private func targetCharacter(for stroke: KeyStroke,
                                 in targetID: String) -> Character? {
        guard let base = inputManager.character(
            forKeyCode: stroke.keyCode,
            shifted: stroke.shifted,
            inSourceID: targetID
        ) else { return nil }
        guard base.isLetter else { return base }
        let text = String(base)
        let cased = stroke.uppercase ? text.uppercased() : text.lowercased()
        return cased.first ?? base
    }

    private func noteTypedCharacter(_ ch: Character,
                                    sourceID: String,
                                    keyCode: UInt16,
                                    shifted: Bool,
                                    uppercase: Bool) {
        typedRun.append(TypedChar(character: ch,
                                  sourceID: sourceID,
                                  keyCode: keyCode,
                                  shifted: shifted,
                                  uppercase: uppercase))
        if typedRun.count > 128 {
            typedRun.removeFirst(typedRun.count - 128)
        }
    }

    private func lastTokenRange() -> Range<Int>? {
        var end = typedRun.count
        while end > 0 && typedRun[end - 1].character.isWhitespace {
            end -= 1
        }
        guard end > 0 else { return nil }

        var start = end
        while start > 0 && !typedRun[start - 1].character.isWhitespace {
            start -= 1
        }
        return start..<end
    }
}
