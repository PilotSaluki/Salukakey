// ══════════════════════════════════════════════════════════════════
//  main.swift — SalukaKey
//  Automatic keyboard layout switcher for macOS
//
//  Build:
//    swiftc -O -o SalukaKey Sources/LayoutCore.swift Sources/main.swift \
//           -framework AppKit -framework Carbon
//
//  Or use the provided build.sh to create a proper .app bundle.
//
//  Permissions required:
//    • Accessibility (System Settings → Privacy & Security → Accessibility)
//    • Input Monitoring (System Settings → Privacy & Security → Input Monitoring)
// ══════════════════════════════════════════════════════════════════

import AppKit
import Carbon
import CoreGraphics
import UniformTypeIdentifiers

// Global reference to the app instance, needed because the CGEventTap
// C callback cannot capture Swift context. (Belt-and-suspenders
// alongside the refcon pointer.)
var gApp: SalukaKeyApp!

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Constants
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Time window for detecting a double-shift gesture (seconds).
private let kDoubleShiftInterval: TimeInterval = 0.30

/// Public GitHub repository page opened from "About SalukaKey".
private let kGitHubRepoURL =
    URL(string: "https://github.com/PilotSaluki/Salukakey")!

/// Virtual keycodes (from Carbon/Events.h).
private let kVK_Delete:     UInt16 = 0x33
private let kVK_Shift:      UInt16 = 0x38
private let kVK_RightShift: UInt16 = 0x3C
private let kVK_ANSI_A:     UInt16 = 0x00
private let kVK_ANSI_C:     UInt16 = 0x08
private let kVK_ANSI_V:     UInt16 = 0x09
private let kVK_Return:     UInt16 = 0x24
private let kVK_Tab:        UInt16 = 0x30
private let kVK_Space:      UInt16 = 0x31
private let kVK_Escape:     UInt16 = 0x35

/// Navigation / editing keys that invalidate the "last typed token"
/// history: the caret is no longer guaranteed to be right after our text.
private let kVK_LeftArrow:     UInt16 = 0x7B
private let kVK_RightArrow:    UInt16 = 0x7C
private let kVK_DownArrow:     UInt16 = 0x7D
private let kVK_UpArrow:       UInt16 = 0x7E
private let kVK_Home:          UInt16 = 0x73
private let kVK_End:           UInt16 = 0x77
private let kVK_PageUp:        UInt16 = 0x74
private let kVK_PageDown:      UInt16 = 0x79
private let kVK_ForwardDelete: UInt16 = 0x75
private let kVK_KeypadEnter:   UInt16 = 0x4C


/// Magic value written into CGEventSource.userData so that
/// the event-tap callback can recognise (and skip) our own
/// simulated keystrokes.
private let kSimulatedEventMarker: Int64 = 0x43_41_52_41   // "CARA"

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - ShiftTracker
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Detects "clean" Shift presses (Shift pressed and released with
/// no other key in between) and distinguishes single-shift from
/// double-shift (two clean presses within `kDoubleShiftInterval`).
final class ShiftTracker {

    enum ShiftGesture {
        case none           // nothing interesting happened
        case singleShift    // one clean Shift tap
        case doubleShift    // two clean Shift taps in quick succession
    }

    private var shiftIsDown = false
    private var otherKeyWhileShift = false
    private var lastCleanShiftTime: Date?

    /// Call on every `.flagsChanged` event.
    /// `shiftPressed`: whether Shift is currently held (from event flags).
    func flagsChanged(shiftPressed: Bool) -> ShiftGesture {
        if shiftPressed && !shiftIsDown {
            // Shift just went down.
            shiftIsDown = true
            otherKeyWhileShift = false
            return .none
        }

        if !shiftPressed && shiftIsDown {
            // Shift just released.
            shiftIsDown = false

            if otherKeyWhileShift {
                // Shift was used for uppercase – not a gesture.
                lastCleanShiftTime = nil
                return .none
            }

            // Clean Shift tap.
            let now = Date()
            if let prev = lastCleanShiftTime,
               now.timeIntervalSince(prev) < kDoubleShiftInterval {
                lastCleanShiftTime = nil
                return .doubleShift
            }
            lastCleanShiftTime = now
            return .singleShift
        }

        return .none
    }

    /// Call on every `.keyDown` to mark that a key was typed while
    /// Shift was held — so it's not a "clean" Shift gesture.
    func keyDown() {
        if shiftIsDown {
            otherKeyWhileShift = true
        }
    }

    /// True when Shift is currently held down.
    var isShiftDown: Bool { shiftIsDown }

    /// Forget any pending gesture (app switch, master switch, etc.).
    func reset() {
        shiftIsDown = false
        otherKeyWhileShift = false
        lastCleanShiftTime = nil
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - KeySimulator
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Posts synthetic CGEvents marked with `kSimulatedEventMarker`
/// so our event-tap callback can recognise and ignore them.
enum KeySimulator {

    /// A dedicated CGEventSource whose `userData` is set to the
    /// marker value, so every event created from it carries the tag.
    private static let source: CGEventSource? = {
        let s = CGEventSource(stateID: .privateState)
        s?.userData = kSimulatedEventMarker
        return s
    }()

    /// Post a single key down + key up.
    static func tap(keyCode: UInt16, flags: CGEventFlags = []) {
        guard let src = source else { return }
        let down = CGEvent(keyboardEventSource: src,
                           virtualKey: keyCode, keyDown: true)
        let up   = CGEvent(keyboardEventSource: src,
                           virtualKey: keyCode, keyDown: false)
        down?.flags = flags
        up?.flags   = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    /// Simulate ⌘C (Copy).
    static func simulateCopy() {
        tap(keyCode: kVK_ANSI_C, flags: .maskCommand)
    }

    /// Simulate ⌘V (Paste).
    ///
    /// Only the key-down carries the Command flag. A key-up with
    /// Command still set can be treated as a second key equivalent by
    /// some AppKit text views, which pastes the text twice.
    static func simulatePaste() {
        guard let src = source else { return }
        let down = CGEvent(keyboardEventSource: src,
                           virtualKey: kVK_ANSI_V, keyDown: true)
        let up = CGEvent(keyboardEventSource: src,
                         virtualKey: kVK_ANSI_V, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = []
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    /// Simulate N × Backspace to erase characters.
    static func simulateBackspace(count: Int) {
        for _ in 0..<count {
            tap(keyCode: kVK_Delete)
        }
    }

    /// Select the previous `count` characters (Shift+Left × count).
    static func selectPreviousCharacters(_ count: Int) {
        guard count > 0 else { return }
        for _ in 0..<count {
            tap(keyCode: kVK_LeftArrow, flags: .maskShift)
        }
    }

    /// Insert literal text through a synthetic keyboard event.
    ///
    /// The characters are carried in the event's Unicode payload, so
    /// they arrive exactly as given regardless of the active layout
    /// or of whether a TIS switch has propagated yet. This is how the
    /// auto-switch retypes the corrected prefix.
    static func typeUnicode(_ text: String) {
        guard let src = source, !text.isEmpty else { return }
        let units = Array(text.utf16)
        var index = 0
        // CGEvent's Unicode payload is limited to 20 UTF-16 units.
        while index < units.count {
            let end = min(index + 16, units.count)
            let chunk = Array(units[index..<end])
            index = end
            guard let down = CGEvent(keyboardEventSource: src,
                                     virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src,
                                   virtualKey: 0, keyDown: false)
            else { continue }
            down.keyboardSetUnicodeString(stringLength: chunk.count,
                                          unicodeString: chunk)
            up.keyboardSetUnicodeString(stringLength: chunk.count,
                                        unicodeString: chunk)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - PasteboardHelper
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Save / restore the general pasteboard around copy-convert-paste
/// operations so the user's clipboard is not clobbered.
enum PasteboardHelper {

    typealias Snapshot = [(NSPasteboard.PasteboardType, Data)]

    /// Standard "do not record this in clipboard history" markers.
    /// They are used by Clipboard History, Maccy, Paste, Raycast and
    /// other pasteboard managers.
    private static let markerTypes: [NSPasteboard.PasteboardType] = [
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
        NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"),
        NSPasteboard.PasteboardType(
            "de.petermaurer.TransientPasteboardType"),
    ]

    private static func markTransient(_ item: NSPasteboardItem) {
        for type in markerTypes {
            item.setString("1", forType: type)
        }
    }

    /// Take a snapshot of the current general pasteboard.
    static func save() -> Snapshot {
        let pb = NSPasteboard.general
        var snap = Snapshot()
        for item in pb.pasteboardItems ?? [] {
            for type in item.types {
                if let data = item.data(forType: type) {
                    snap.append((type, data))
                }
            }
        }
        return snap
    }

    /// Restore a previously saved snapshot. An empty snapshot means
    /// the clipboard was empty before us, so leave it empty. The
    /// restored item is marked transient so a clipboard manager does
    /// not add a duplicate entry for the restore itself.
    static func restore(_ snap: Snapshot) {
        let pb = NSPasteboard.general
        pb.clearContents()
        guard !snap.isEmpty else { return }
        let item = NSPasteboardItem()
        for (type, data) in snap {
            item.setData(data, forType: type)
        }
        markTransient(item)
        pb.writeObjects([item])
    }

    /// Read the current pasteboard as a plain string.
    static func readString() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    /// Write a plain string to the pasteboard, marked transient.
    static func writeString(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(s, forType: .string)
        markTransient(item)
        pb.writeObjects([item])
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - InputLogger
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Optional append-only diagnostics log.
///
/// **Disabled in release builds and not exposed in the UI.** The code
/// remains for local debugging, but normal users never get a log file.
final class InputLogger {

    static let shared = InputLogger()

    private let queue = DispatchQueue(
        label: "com.pilot.SalukaKey.input-log")
    private let fileManager = FileManager.default
    private let fileURL: URL
    private var handle: FileHandle?
    private var linesWritten = 0

    private(set) var isEnabled: Bool

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private init() {
        let dir = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/SalukaKey",
                                    isDirectory: true)
        fileURL = dir.appendingPathComponent("input.log")

        // Release builds never create the directory or a log file.
        // `setEnabled(true)` is kept only for local debugging.
        isEnabled = false
    }

    var url: URL { fileURL }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled,
                                  forKey: "InputLoggingEnabled")
        if enabled {
            queue.sync {
                self.openHandleLocked()
                self.rotateIfNeededLocked()
            }
            log("logging enabled")
        } else {
            queue.sync {
                self.handle?.closeFile()
                self.handle = nil
            }
        }
    }

    func log(_ message: String) {
        guard isEnabled else { return }

        let stamp = Self.timestampFormatter.string(from: Date())
        let lines = message.split(separator: "\n",
                                  omittingEmptySubsequences: false)
        var payload = ""
        for line in lines {
            payload += "\(stamp) | \(line)\n"
        }
        let data = Data(payload.utf8)
        let lineCount = lines.count

        queue.async { [weak self] in
            guard let self = self, let handle = self.handle else {
                return
            }
            do {
                try handle.write(contentsOf: data)
                self.linesWritten += lineCount
                if self.linesWritten >= 2000 {
                    self.linesWritten = 0
                    self.rotateIfNeededLocked()
                }
            } catch {
                // Logging must never break typing.
            }
        }
    }

    func flush() {
        queue.sync {
            try? self.handle?.synchronize()
        }
    }

    func clear() {
        guard isEnabled else { return }
        queue.sync {
            self.handle?.closeFile()
            self.handle = nil
            try? self.fileManager.removeItem(at: self.fileURL)
            self.openHandleLocked()
        }
        log("log cleared")
    }

    // ── Private (queue-only) ────────────────────────────────

    private func openHandleLocked() {
        let dir = fileURL.deletingLastPathComponent()
        try? fileManager.createDirectory(
            at: dir, withIntermediateDirectories: true)
        if !fileManager.fileExists(atPath: fileURL.path) {
            fileManager.createFile(atPath: fileURL.path, contents: nil)
            // The log contains typed text; keep it owner-only.
            try? fileManager.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path)
        }
        handle = try? FileHandle(forWritingTo: fileURL)
        handle?.seekToEndOfFile()
    }

    private func rotateIfNeededLocked() {
        guard let attrs = try? fileManager.attributesOfItem(
                atPath: fileURL.path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size > 5_000_000 else { return }

        handle?.closeFile()
        handle = nil

        let old = fileURL.appendingPathExtension("1")
        try? fileManager.removeItem(at: old)
        try? fileManager.moveItem(at: fileURL, to: old)

        fileManager.createFile(atPath: fileURL.path, contents: nil)
        openHandleLocked()
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - SalukaKeyApp
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// The main controller: sets up the status-bar item, the event tap,
/// and orchestrates shift-tracking, auto-switching, and text
/// conversion.
final class SalukaKeyApp: NSObject, NSApplicationDelegate {

    // ── Sub-components ───────────────────────────────────────
    let inputManager = InputSourceManager()
    let shiftTracker = ShiftTracker()
    let wordExceptions = WordExceptionStore()
    lazy var typingEngine: TypingEngine = {
        let engine = TypingEngine(
            inputManager: inputManager,
            exceptions: wordExceptions,
            selectLayout: { [weak self] targetID in
                guard let self = self else { return false }
                let switched = self.inputManager.selectByID(targetID)
                self.updateStatusTitle()
                return switched
            }
        )
        engine.log = { InputLogger.shared.log($0) }
        return engine
    }()

    // ── Status bar ───────────────────────────────────────────
    private var statusItem: NSStatusItem!
    private var autoSwitchItem: NSMenuItem?
    private var allFunctionsItem: NSMenuItem?
    private var shiftSwitchItem: NSMenuItem?
    private var aboutWindowController: AboutWindowController?
    private var exclusionsWindowController: ExclusionsWindowController?
    private var wordExceptionsWindowController:
        WordExceptionsWindowController?

    // ── Exclusions ───────────────────────────────────────────
    private var frontmostBundleID: String?
    private var excludedBundleIDs: Set<String> = []

    // ── Event tap ────────────────────────────────────────────
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    /// PID for which `AXManualAccessibility`/`AXEnhancedUserInterface`
    /// has already been enabled.
    private var axEnabledPID: pid_t = -1

    /// True after a user gesture that normally creates a text
    /// selection: mouse drag, double-click, Shift+arrows, Cmd+A.
    /// Used as a safe signal to copy the selection in apps (Chrome,
    /// Electron) that do not expose `AXSelectedText`.
    private var selectionLikely = false

    // ── Undo / history ───────────────────────────────────────
    /// Last automatic (or single-shift) layout switch, for undo.
    var lastSwitch: SwitchRecord? {
        get { typingEngine.lastSwitch }
        set { typingEngine.lastSwitch = newValue }
    }

    // ── Simulation guard ─────────────────────────────────────
    /// True while we are posting simulated key events (to avoid
    /// infinite recursion in the tap callback).
    var isSimulating = false

    /// Automatic corrections can be switched off from the menu bar.
    /// Single Shift and double Shift keep working.
    var autoSwitchEnabled: Bool = {
        if UserDefaults.standard.object(forKey: "AutoSwitchEnabled")
            == nil { return true }
        return UserDefaults.standard.bool(forKey: "AutoSwitchEnabled")
    }()

    /// Single-Shift layout switching can be switched off independently.
    var shiftSwitchEnabled: Bool = {
        if UserDefaults.standard.object(forKey: "ShiftSwitchEnabled")
            == nil { return true }
        return UserDefaults.standard.bool(forKey: "ShiftSwitchEnabled")
    }()

    /// Master switch: disables auto-switch and double-Shift, while
    /// single Shift keeps cycling the layout.
    var allFunctionsDisabled: Bool = {
        if UserDefaults.standard.object(forKey: "AllFunctionsDisabled")
            == nil { return false }
        return UserDefaults.standard.bool(
            forKey: "AllFunctionsDisabled")
    }()

    // ══════════════════════════════════════════════════════════
    // MARK: NSApplicationDelegate
    // ══════════════════════════════════════════════════════════

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Load the bundled icon explicitly so the Dock and About
        // window get it even when the executable is launched directly
        // from Terminal.
        if let iconURL = Bundle.main.url(forResource: "AppIcon",
                                         withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = icon
        }

        // 1. Check / request Accessibility permission.
        requestAccessibility()
        enableAccessibilityForFrontmostApp()

        // Load the spelling dictionaries before the first word.
        LanguageHeuristics.warmUpSpellChecker()

        // Load persisted exclusions before the event tap starts.
        wordExceptions.log = { InputLogger.shared.log($0) }
        loadExcludedApps()
        loadWordExceptions()
        syncEngineFlags()
        frontmostBundleID =
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        // 2. Build the status-bar item.
        setupStatusItem()

        // 3. Install the CGEventTap.
        if !installEventTap() {
            let alert = NSAlert()
            alert.messageText = "SalukaKey"
            alert.informativeText =
                "Could not create the keyboard event tap.\n\n"
                + "Please grant Accessibility and/or Input Monitoring "
                + "permissions in\n"
                + "System Settings → Privacy & Security,\n"
                + "then relaunch the app."
            alert.alertStyle = .critical
            alert.addButton(withTitle: "Quit")
            alert.runModal()
            NSApp.terminate(nil)
        }

        // 4. Listen for system-wide input-source changes so we
        //    can update the menu-bar indicator.
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(inputSourceDidChange),
            name: NSNotification.Name(
                kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil
        )

        // 5. A different app means a different caret: forget the
        //    text behind the cursor.
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeAppDidChange(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        updateStatusTitle()

        let sourceCount = inputManager.enabledSources().count
        let mapCount = inputManager.maps.count
        NSLog("[SalukaKey] Ready. %d input sources, %d maps.",
              sourceCount, mapCount)
        InputLogger.shared.log(
            "READY sources=\(sourceCount) maps=\(mapCount) "
            + "log=\(InputLogger.shared.url.path)")
    }

    func applicationWillTerminate(_ notification: Notification) {
        InputLogger.shared.log(
            "================ SalukaKey stopped ==============")
        InputLogger.shared.flush()
    }

    func applicationShouldTerminateAfterLastWindowClosed(
        _ sender: NSApplication
    ) -> Bool {
        // The app lives in the menu bar even when About is closed.
        return false
    }

    // ══════════════════════════════════════════════════════════
    // MARK: Status bar
    // ══════════════════════════════════════════════════════════

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(
            withLength: NSStatusItem.variableLength)

        let menu = NSMenu()
        menu.autoenablesItems = false

        let autoItem = NSMenuItem(
            title: "Автоисправление текста",
            action: #selector(toggleAutoSwitch(_:)),
            keyEquivalent: "")
        autoItem.target = self
        autoSwitchItem = autoItem
        menu.addItem(autoItem)

        let allItem = NSMenuItem(
            title: "Отключение всех функций",
            action: #selector(toggleAllFunctions(_:)),
            keyEquivalent: "")
        allItem.target = self
        allFunctionsItem = allItem
        menu.addItem(allItem)

        let shiftItem = NSMenuItem(
            title: "Shift для смены раскладки",
            action: #selector(toggleShiftSwitch(_:)),
            keyEquivalent: "")
        shiftItem.target = self
        shiftSwitchItem = shiftItem
        menu.addItem(shiftItem)

        let exclusionsItem = NSMenuItem(
            title: "Программы исключения",
            action: #selector(showExclusions),
            keyEquivalent: "")
        exclusionsItem.target = self
        menu.addItem(exclusionsItem)

        let wordsItem = NSMenuItem(
            title: "Слова-исключения...",
            action: #selector(showWordExceptions),
            keyEquivalent: "")
        wordsItem.target = self
        menu.addItem(wordsItem)

        let aboutItem = NSMenuItem(
            title: "About SalukaKey",
            action: #selector(showAbout),
            keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        let quitItem = NSMenuItem(
            title: "Quit SalukaKey",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q")
        quitItem.target = NSApp
        menu.addItem(quitItem)

        statusItem.menu = menu
        updateMenuStates()
    }

    /// Keep the six status-menu items in sync with persisted state.
    private func updateMenuStates() {
        autoSwitchItem?.state = autoSwitchEnabled ? .on : .off
        allFunctionsItem?.state = allFunctionsDisabled ? .on : .off
        shiftSwitchItem?.state = shiftSwitchEnabled ? .on : .off

        // Auto-switch is overridden by the master switch. Single
        // Shift remains independent and keeps working.
        autoSwitchItem?.isEnabled = !allFunctionsDisabled
        shiftSwitchItem?.isEnabled = true
        allFunctionsItem?.isEnabled = true
    }

    @objc private func showAbout() {
        if aboutWindowController == nil {
            aboutWindowController = AboutWindowController()
        }
        aboutWindowController?.showWindow(nil)
        aboutWindowController?.window?.center()
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func toggleAutoSwitch(_ sender: NSMenuItem) {
        guard !allFunctionsDisabled else { return }
        autoSwitchEnabled.toggle()
        UserDefaults.standard.set(autoSwitchEnabled,
                                  forKey: "AutoSwitchEnabled")
        syncEngineFlags()
        updateMenuStates()
    }

    @objc private func toggleAllFunctions(_ sender: NSMenuItem) {
        allFunctionsDisabled.toggle()
        UserDefaults.standard.set(allFunctionsDisabled,
                                  forKey: "AllFunctionsDisabled")

        if allFunctionsDisabled {
            typingEngine.clearAll()
            selectionLikely = false
        }
        syncEngineFlags()
        shiftTracker.reset()
        updateMenuStates()
    }

    private func syncEngineFlags() {
        typingEngine.autoSwitchEnabled =
            autoSwitchEnabled && !allFunctionsDisabled
    }

    @objc private func toggleShiftSwitch(_ sender: NSMenuItem) {
        shiftSwitchEnabled.toggle()
        UserDefaults.standard.set(shiftSwitchEnabled,
                                  forKey: "ShiftSwitchEnabled")
        updateMenuStates()
    }

    @objc private func showExclusions() {
        if exclusionsWindowController == nil {
            let controller = ExclusionsWindowController()
            controller.onChange = { [weak self] in
                self?.loadExcludedApps()
                self?.shiftTracker.reset()
            }
            exclusionsWindowController = controller
        }
        exclusionsWindowController?.refresh()
        exclusionsWindowController?.showWindow(nil)
        exclusionsWindowController?.window?.center()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Reload the persisted exclusion list.
    private func loadExcludedApps() {
        let ids = UserDefaults.standard.stringArray(
            forKey: "ExcludedBundleIDs") ?? []
        excludedBundleIDs = Set(ids)
    }

    // ══════════════════════════════════════════════════════════
    // MARK: Word exceptions
    // ══════════════════════════════════════════════════════════

    @objc private func showWordExceptions() {
        if wordExceptionsWindowController == nil {
            let controller = WordExceptionsWindowController(
                store: wordExceptions)
            controller.onChange = { [weak self] in
                self?.typingEngine.clearPendingExceptionUndo()
            }
            wordExceptionsWindowController = controller
        }
        wordExceptionsWindowController?.refresh()
        wordExceptionsWindowController?.showWindow(nil)
        wordExceptionsWindowController?.window?.center()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Reload the persisted word list and the auto-learn counters.
    private func loadWordExceptions() {
        wordExceptions.load()
    }

    private func isExcludedFrontmostApp() -> Bool {
        guard let id = frontmostBundleID else { return false }
        return excludedBundleIDs.contains(id)
    }

    /// Update the menu-bar title to reflect the current layout.
    func updateStatusTitle() {
        guard let src = inputManager.currentSource(),
              let name = inputManager.sourceName(src) else {
            statusItem?.button?.title = "⌨"
            return
        }
        // Show an abbreviated tag, e.g. "EN", "RU".
        let tag: String
        let lower = name.lowercased()
        if lower.contains("russian") || lower.contains("русск") {
            tag = "RU"
        } else if lower.contains("u.s.") || lower.contains("abc")
                    || lower.contains("british") || lower.contains("english") {
            tag = "EN"
        } else {
            // Use the first two letters of the name.
            tag = String(name.prefix(2)).uppercased()
        }
        statusItem?.button?.title = tag
    }

    @objc private func inputSourceDidChange() {
        InputLogger.shared.log(
            "LAYOUT changed to \(inputManager.currentSourceID() ?? "?")")
        updateStatusTitle()
        // Rebuild maps when sources change (e.g. user adds a layout).
        inputManager.rebuildMaps()
    }

    @objc private func activeAppDidChange(_ notification: Notification) {
        // Be conservative: the new app has its own caret and text.
        InputLogger.shared.log("APP switch -> clear token")
        frontmostBundleID =
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        typingEngine.clearAll()
        selectionLikely = false
        shiftTracker.reset()
        axEnabledPID = -1
        enableAccessibilityForFrontmostApp()
    }

    // ══════════════════════════════════════════════════════════
    // MARK: Accessibility
    // ══════════════════════════════════════════════════════════

    private func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true]
            as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(opts)
        InputLogger.shared.log("ACCESSIBILITY trusted=\(trusted ? 1 : 0)")
        if !trusted {
            NSLog("[SalukaKey] Accessibility permission not yet granted. "
                + "Some features will not work until you approve it "
                + "in System Settings.")
        }
    }

    // ══════════════════════════════════════════════════════════
    // MARK: Event tap
    // ══════════════════════════════════════════════════════════

    private func installEventTap() -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.otherMouseDown.rawValue)

        // Use Unmanaged to pass `self` as the refcon pointer.
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            // Active tap: needed to swallow the boundary key while a
            // whole-word correction is being applied. The callback
            // returns the event unchanged unless it explicitly
            // consumed one.
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: eventTapCallbackFunc,
            userInfo: refcon
        ) else {
            InputLogger.shared.log("EVENT TAP create failed")
            return false
        }

        eventTap = tap
        let rlSrc = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = rlSrc
        CFRunLoopAddSource(CFRunLoopGetMain(), rlSrc, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    // ══════════════════════════════════════════════════════════
    // MARK: Event handling (called from the C callback)
    // ══════════════════════════════════════════════════════════

    /// Main entry point from the C event-tap callback.
    ///
    /// Returns `true` when the event must be swallowed (the caller
    /// then returns `nil` from the tap callback). Only whole-word
    /// boundary corrections consume an event; everything else is
    /// passed through untouched.
    @discardableResult
    func handleEvent(_ event: CGEvent, type: CGEventType) -> Bool {
        // Re-enable the tap if the system disabled it.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            InputLogger.shared.log("EVENT TAP re-enabled (\(type))")
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return false
        }

        // Skip our own simulated events.
        if event.getIntegerValueField(.eventSourceUserData)
            == kSimulatedEventMarker {
            return false
        }
        if isSimulating { return false }

        // Never read, log or rewrite anything while a password field
        // has secure input enabled.
        if IsSecureEventInputEnabled() { return false }

        // Fully excluded app: SalukaKey does nothing at all.
        if isExcludedFrontmostApp() { return false }

        // Master switch: only single-Shift layout cycling remains.
        // Do not touch word buffers, selections or the pasteboard.
        if allFunctionsDisabled {
            switch type {
            case .flagsChanged:
                handleFlagsChanged(event)
            case .keyDown:
                // Still needed so Shift+letter is not mistaken for a
                // clean Shift tap.
                shiftTracker.keyDown()
            default:
                break
            }
            return false
        }

        switch type {
        case .flagsChanged:
            handleFlagsChanged(event)
            return false
        case .keyDown:
            return handleKeyDown(event)
        case .leftMouseDown:
            // A click can move the caret anywhere — forget what was
            // typed before it. A double-click or Shift+click is a
            // word/range selection, so remember that for double-Shift.
            let clickCount = event.getIntegerValueField(
                .mouseEventClickState)
            let extending = event.flags.contains(.maskShift)
            selectionLikely = clickCount >= 2 || extending
            InputLogger.shared.log(
                "MOUSE click count=\(clickCount) "
                + "shift=\(extending ? 1 : 0) "
                + "selection=\(selectionLikely ? 1 : 0)")
            typingEngine.handleHardBoundary()
            return false
        case .leftMouseDragged:
            // Dragging is how a selection is made with the mouse.
            selectionLikely = true
            return false
        case .rightMouseDown, .otherMouseDown:
            InputLogger.shared.log("MOUSE click -> clear token")
            selectionLikely = false
            typingEngine.handleHardBoundary()
            return false
        default:
            return false
        }
    }

    // ── Flags changed (Shift tracking) ───────────────────────

    private func handleFlagsChanged(_ event: CGEvent) {
        let flags = event.flags
        let shiftPressed = flags.contains(.maskShift)
        let wasDown = shiftTracker.isShiftDown

        let gesture = shiftTracker.flagsChanged(shiftPressed: shiftPressed)

        if shiftPressed != wasDown {
            InputLogger.shared.log(
                "SHIFT \(shiftPressed ? "down" : "up") "
                + "gesture=\(gesture) "
                + "layout=\(inputManager.currentSourceID() ?? "?")")
        }

        switch gesture {
        case .none:
            break
        case .singleShift:
            performSingleShift()
        case .doubleShift:
            performDoubleShift()
        }
    }

    // ── Key down (word buffer + auto-switch) ─────────────────

    /// Resolve the typed character through the current layout's map.
    ///
    /// **Never trust the CGEvent's Unicode string for plain keys.**
    /// On macOS an event's `keyboardGetUnicodeString` is filled using
    /// the *global / WindowServer* layout, while every app may have
    /// its own per-app input source. When those disagree (Chrome,
    /// VS Code, etc.) the event string describes a character the
    /// focused app never received. The keycode + TIS source is the
    /// only description that matches what the focused app inserts.
    ///
    /// Option/Cmd/Ctrl combinations (dead keys, accents, shortcuts)
    /// fall back to the event's string.
    private func resolvedCharacter(keyCode: UInt16,
                                   flags: CGEventFlags,
                                   eventChar: Character?) -> Character? {
        guard !flags.contains(.maskAlternate),
              !flags.contains(.maskCommand),
              !flags.contains(.maskControl) else { return eventChar }

        guard let layoutID = inputManager.currentSourceID(),
              let mapped = inputManager.character(
                  forKeyCode: keyCode,
                  shifted: flags.contains(.maskShift),
                  inSourceID: layoutID)
        else { return eventChar }

        if flags.contains(.maskAlphaShift), mapped.isLetter {
            // Caps Lock toggles the case. With Shift held the map
            // already gives an uppercase letter, so Caps Lock makes
            // it lowercase again.
            let text = String(mapped)
            let toggled = mapped.isUppercase
                ? text.lowercased()
                : text.uppercased()
            return toggled.first ?? mapped
        }
        return mapped
    }

    private func handleKeyDown(_ event: CGEvent) -> Bool {
        // Tell the shift tracker that a key was pressed.
        shiftTracker.keyDown()

        let keyCode = UInt16(event.getIntegerValueField(
            .keyboardEventKeycode))
        let flags = event.flags

        // Extract the unicode character before the special-key
        // handling, so the log also records Backspace/arrows/Return.
        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        event.keyboardGetUnicodeString(
            maxStringLength: 4,
            actualStringLength: &length,
            unicodeString: &chars)
        let eventChar: Character? = length > 0
            ? String(utf16CodeUnits: chars, count: length).first
            : nil
        let ch = resolvedCharacter(keyCode: keyCode,
                                   flags: flags,
                                   eventChar: eventChar)

        let token = String(typingEngine.typedRun.map { $0.character })
        let word = String(typingEngine.wordBuffer.map { $0.character })
        InputLogger.shared.log(
            "KEY kc=\(keyCode) char=\(eventChar.map(debugChar) ?? "-")"
            + " mapped=\(ch.map(debugChar) ?? "-")"
            + " shift=\(flags.contains(.maskShift) ? 1 : 0)"
            + " caps=\(flags.contains(.maskAlphaShift) ? 1 : 0)"
            + " cmd=\(flags.contains(.maskCommand) ? 1 : 0)"
            + " opt=\(flags.contains(.maskAlternate) ? 1 : 0)"
            + " ctrl=\(flags.contains(.maskControl) ? 1 : 0)"
            + " layout=\(inputManager.currentSourceID() ?? "?")"
            + " word=\(String(reflecting: word))"
            + " token=\(String(reflecting: token))")

        // Track whether the user just made a selection. This is the
        // safe signal for Chrome/Electron, which do not expose
        // AXSelectedText: only then may we copy the selection with
        // ⌘C. In editors such as VS Code, ⌘C without a selection
        // copies the whole line, so this flag must be accurate.
        let extendsSelection: Bool
        switch keyCode {
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown:
            extendsSelection = true
        default:
            extendsSelection = false
        }
        if flags.contains(.maskCommand) {
            if keyCode == kVK_ANSI_A {
                selectionLikely = true          // ⌘A
            } else if keyCode == kVK_ANSI_C {
                // ⌘C does not change the selection; keep the flag.
            } else if flags.contains(.maskShift) && extendsSelection {
                selectionLikely = true          // ⌘⇧← etc.
            } else {
                selectionLikely = false
            }
        } else if flags.contains(.maskShift) && extendsSelection {
            selectionLikely = true              // ⇧← etc.
        } else {
            // Any other key (letter, space, Backspace, plain arrow…)
            // replaces or collapses the selection.
            selectionLikely = false
        }

        // Command / Control shortcuts can move the caret, change the
        // document, or invoke a menu — our idea of "what was typed
        // last" is no longer reliable.
        if flags.contains(.maskCommand) || flags.contains(.maskControl) {
            InputLogger.shared.log("KEY cmd/ctrl -> clear token")
            typingEngine.handleHardBoundary()
            return false
        }

        switch keyCode {
        case kVK_Delete:
            let opt = flags.contains(.maskAlternate)
            typingEngine.handleBackspace(optionPressed: opt)
            if opt {
                InputLogger.shared.log("BACKSPACE option -> clear token")
            } else {
                InputLogger.shared.log(
                    "BACKSPACE -> token="
                    + String(reflecting: String(
                        typingEngine.typedRun.map { $0.character })))
            }
            return false
        case kVK_ForwardDelete,
             kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown,
             kVK_Return, kVK_KeypadEnter, kVK_Tab, kVK_Escape:
            InputLogger.shared.log(
                "BOUNDARY kc=\(keyCode) -> clear token")
            typingEngine.handleHardBoundary()
            return false
        default:
            break
        }

        guard let ch = ch, let curID = inputManager.currentSourceID() else {
            return false
        }
        let shifted = flags.contains(.maskShift)
        let uppercase = ch.isLetter ? ch.isUppercase : shifted

        let action = typingEngine.handleKey(
            keyCode: keyCode,
            character: ch,
            shifted: shifted,
            uppercase: uppercase,
            currentSourceID: curID
        )

        switch action {
        case .passThrough:
            return false
        case .replace(let deleteCount, let insertText, _):
            if deleteCount > 0 {
                KeySimulator.simulateBackspace(count: deleteCount)
            }
            KeySimulator.typeUnicode(insertText)
            return true
        }
    }

    private func debugChar(_ ch: Character) -> String {
        String(reflecting: ch)
    }

    // ══════════════════════════════════════════════════════════
    // MARK: Single Shift → cycle layout
    // ══════════════════════════════════════════════════════════

    private func performSingleShift() {
        guard shiftSwitchEnabled else { return }
        let prevID = inputManager.currentSourceID()
        inputManager.cycleToNext()
        let newID = inputManager.currentSourceID()

        InputLogger.shared.log(
            "SINGLE-SHIFT \(prevID ?? "?") -> \(newID ?? "?")")

        typingEngine.noteSingleShift(from: prevID, to: newID)
        updateStatusTitle()
    }

    // ══════════════════════════════════════════════════════════
    // MARK: Double Shift → transliterate or undo
    // ══════════════════════════════════════════════════════════

    private func performDoubleShift() {
        guard !allFunctionsDisabled else { return }
        // Let the second Shift release finish, then start the
        // copy → convert → paste sequence on the run loop.
        DispatchQueue.main.async { [weak self] in
            self?.startDoubleShiftConversion()
        }
    }

    /// Convert the current selection if there is one. Otherwise
    /// convert the last typed token. If neither exists, undo the
    /// switch.
    ///
    /// The selection is checked first: the user may double-Shift a
    /// word ten lines above, and converting the last token instead
    /// would be wrong. Reading it through Accessibility is safe even
    /// when there is no selection (unlike a ⌘C probe, which copies
    /// the whole line in VS Code).
    private func startDoubleShiftConversion() {
        // The first Shift of the pair already cycled the layout, so
        // this is the layout that was active while typing.
        let fallbackSourceID = lastSwitch?.previousSourceID
        let hadSelectionGesture = selectionLikely
        selectionLikely = false

        isSimulating = true
        enableAccessibilityForFrontmostApp()

        InputLogger.shared.log(
            "DBL start token="
            + String(reflecting: String(
                typingEngine.typedRun.map { $0.character }))
            + " fallback=\(fallbackSourceID ?? "?")"
            + " selectionGesture=\(hadSelectionGesture ? 1 : 0)")

        // ── 0. Undo a word-exception correction.
        if !hadSelectionGesture,
           typingEngine.pendingExceptionUndo != nil,
           let result = typingEngine.doubleShiftLastToken(
               fallbackSourceID: fallbackSourceID),
           result.isExceptionUndo {
            applyDoubleShiftTokenResult(result)
            InputLogger.shared.log(
                "WORD-EXCEPTION undo token="
                + String(reflecting: result.insertText))
            return
        }
        typingEngine.clearPendingExceptionUndo()

        // ── 1. Accessibility can read the selection.
        if let selectedText = selectedTextViaAX() {
            if !selectedText.isEmpty {
                InputLogger.shared.log(
                    "DBL selection len=\(selectedText.count) "
                    + "text=\(String(reflecting: selectedText))")
                convertSelectionText(selectedText,
                                     preferredSourceID: fallbackSourceID,
                                     savedPB: nil)
                return
            }
            InputLogger.shared.log("DBL AX selection is empty")
        } else {
            InputLogger.shared.log("DBL AX selection unavailable")
        }

        // ── 2. Chrome/Electron: AX unavailable, but the user made a
        //       selection gesture. Copy it once; every write we make
        //       to the pasteboard carries transient markers.
        if hadSelectionGesture {
            tryCopySelectionThenContinue(
                fallbackSourceID: fallbackSourceID)
            return
        }

        // ── 3. No selection: last typed token, no clipboard.
        continueWithToken(fallbackSourceID: fallbackSourceID)
    }

    /// Copy the current selection with ⌘C, then convert it.
    ///
    /// Only called when a selection gesture was observed, so VS Code's
    /// "⌘C with no selection copies the current line" quirk cannot
    /// trigger a conversion by itself.
    private func tryCopySelectionThenContinue(
        fallbackSourceID: String?
    ) {
        let savedPB = PasteboardHelper.save()
        InputLogger.shared.log("DBL copying selection with Cmd+C")
        NSPasteboard.general.clearContents()
        KeySimulator.simulateCopy()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            [weak self] in
            guard let self = self else { return }

            if let text = PasteboardHelper.readString(), !text.isEmpty {
                InputLogger.shared.log(
                    "DBL copied selection len=\(text.count) "
                    + "text=\(String(reflecting: text))")
                self.convertSelectionText(
                    text,
                    preferredSourceID: fallbackSourceID,
                    savedPB: savedPB)
            } else {
                InputLogger.shared.log(
                    "DBL copied selection empty -> token")
                // We cleared the clipboard: put the user's item back.
                PasteboardHelper.restore(savedPB)
                self.continueWithToken(
                    fallbackSourceID: fallbackSourceID)
            }
        }
    }

    /// Convert a user selection.
    ///
    /// `savedPB` is non-nil only when a ⌘C probe was used; then the
    /// original clipboard must be restored even if AX handles the
    /// replacement.
    private func convertSelectionText(
        _ text: String,
        preferredSourceID: String?,
        savedPB: PasteboardHelper.Snapshot?
    ) {
        guard let pair = inputManager.conversionPair(
            for: text,
            preferredSourceID: preferredSourceID
        ) else {
            InputLogger.shared.log(
                "DBL no conversion pair for "
                + String(reflecting: text))
            if let savedPB { PasteboardHelper.restore(savedPB) }
            revertLayoutSwitch()
            return
        }

        let converted = inputManager.convertText(text,
                                                 from: pair.src,
                                                 to: pair.dst)
        InputLogger.shared.log(
            "DBL convert \(pair.src) -> \(pair.dst) "
            + "text=\(String(reflecting: text)) "
            + "converted=\(String(reflecting: converted))")

        if wordExceptions.recordManualCorrection(from: text, to: converted) {
            wordExceptionsWindowController?.refresh()
        }

        // Preferred path: direct Accessibility replacement. It never
        // touches NSPasteboard and can keep the text selected.
        let result = replaceSelectedTextViaAX(converted)
        if result.replaced {
            InputLogger.shared.log(
                "DBL replaced selection via AX "
                + "selectionKept=\(result.selectionKept ? 1 : 0)")
            applyConvertedLayout(pair)
            typingEngine.setTypedRun(converted, sourceID: pair.dst)
            selectionLikely = result.selectionKept
            if let savedPB { PasteboardHelper.restore(savedPB) }
            endSimulation(after: 0.10)
            return
        }

        // Fallback: paste, with transient markers on every write.
        let snapshot = savedPB ?? PasteboardHelper.save()
        pasteSelection(converted, pair: pair, savedPB: snapshot)
    }

    /// Paste converted text over the current selection. Only used
    /// when Accessibility cannot write to the focused element.
    private func pasteSelection(
        _ converted: String,
        pair: (src: String, dst: String),
        savedPB: PasteboardHelper.Snapshot
    ) {
        applyConvertedLayout(pair)
        InputLogger.shared.log("DBL paste conversion (marked)")
        PasteboardHelper.writeString(converted)
        KeySimulator.simulatePaste()

        // A paste collapses the selection. Remember the pasted text
        // so the next double-Shift can still cycle it.
        typingEngine.setTypedRun(converted, sourceID: pair.dst)
        selectionLikely = false
        schedulePasteboardRestore(savedPB)
        endSimulation(after: 0.10)
    }

    /// The last-token path. It never touches the clipboard:
    /// Backspace the old token, type the new one as Unicode.
    private func continueWithToken(fallbackSourceID: String?) {
        guard let result = typingEngine.doubleShiftLastToken(
            fallbackSourceID: fallbackSourceID
        ) else {
            InputLogger.shared.log("DBL no selection, no token")
            revertLayoutSwitch()
            return
        }

        InputLogger.shared.log(
            "DBL token-convert \(result.srcID) -> \(result.dstID) "
            + "text=\(String(reflecting: result.originalText)) "
            + "converted=\(String(reflecting: result.convertedText))")

        applyDoubleShiftTokenResult(result)
    }

    private func applyDoubleShiftTokenResult(
        _ result: TypingEngine.DoubleShiftTokenResult
    ) {
        applyConvertedLayout((result.srcID, result.dstID))

        for _ in 0..<result.trailingSpaces {
            KeySimulator.tap(keyCode: kVK_LeftArrow)
        }
        KeySimulator.simulateBackspace(count: result.deleteCount)
        KeySimulator.typeUnicode(result.insertText)
        for _ in 0..<result.trailingSpaces {
            KeySimulator.tap(keyCode: kVK_RightArrow)
        }

        if result.addedAutoException {
            wordExceptionsWindowController?.refresh()
        }
        selectionLikely = false

        InputLogger.shared.log(
            "DBL token-retype \(String(reflecting: result.insertText))")
        endSimulation(after: 0.10)
    }

    /// Switch to the destination layout and remember the conversion
    /// for undo / the status item.
    private func applyConvertedLayout(_ pair: (src: String, dst: String)) {
        inputManager.selectByID(pair.dst)
        updateStatusTitle()
        lastSwitch = SwitchRecord(previousSourceID: pair.src,
                                  newSourceID: pair.dst,
                                  timestamp: Date())
    }

    /// Undo the first Shift's layout cycle when there was nothing to
    /// convert. Does not touch the pasteboard.
    private func revertLayoutSwitch() {
        if let record = lastSwitch {
            inputManager.selectByID(record.previousSourceID)
            lastSwitch = nil
            updateStatusTitle()
        }
        endSimulation(after: 0.02)
    }

    /// The system-wide focused UI element, if Accessibility can
    /// provide it.
    private func focusedElementViaAX() -> AXUIElement? {
        enableAccessibilityForFrontmostApp()

        let systemWide = AXUIElementCreateSystemWide()
        // Never let a hung app block our event tap for long.
        AXUIElementSetMessagingTimeout(systemWide, 0.5)

        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
                systemWide,
                kAXFocusedUIElementAttribute as CFString,
                &focusedRef) == .success,
              let focused = focusedRef,
              CFGetTypeID(focused) == AXUIElementGetTypeID()
        else { return nil }

        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.5)
        return element
    }

    /// Ask the frontmost app to expose its accessibility tree.
    ///
    /// Chromium/Electron keep web-content accessibility off until a
    /// client sets one of these attributes. `AXManualAccessibility`
    /// is the Chromium-specific switch, `AXEnhancedUserInterface`
    /// the AppKit-compatible one.
    private func enableAccessibilityForFrontmostApp() {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return
        }
        let pid = app.processIdentifier
        if axEnabledPID == pid { return }

        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.5)
        let s1 = AXUIElementSetAttributeValue(
            axApp,
            "AXManualAccessibility" as CFString,
            kCFBooleanTrue)
        let s2 = AXUIElementSetAttributeValue(
            axApp,
            "AXEnhancedUserInterface" as CFString,
            kCFBooleanTrue)
        if s1 == .success || s2 == .success {
            axEnabledPID = pid
        }
    }

    /// Selected text of the system-wide focused UI element.
    ///
    /// - Returns `""` when the app explicitly reports no selection.
    /// - Returns `nil` when the attribute is unavailable or the call
    ///   fails (unknown state — callers must not assume a selection).
    ///
    /// Chrome and Electron apps often do not expose `AXSelectedText`,
    /// even though they do expose `AXSelectedTextRange`. In that case
    /// ask for the substring by range, or slice the full `AXValue`.
    private func selectedTextViaAX() -> String? {
        guard let element = focusedElementViaAX() else { return nil }

        // 1. The standard attribute. Some apps return an empty
        //    string even when there is a selection, so an empty
        //    value is not conclusive.
        var selectedRef: CFTypeRef?
        let selectedStatus = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextAttribute as CFString,
            &selectedRef)
        if selectedStatus == .success,
           let text = selectedRef as? String,
           !text.isEmpty {
            return text
        }

        // 2. Selected range. This is what Chromium exposes.
        guard let selection = selectedRangeViaAX(element) else {
            return selectedStatus == .success ? "" : nil
        }
        if selection.range.length == 0 { return "" }

        // 3. Ask the app for the substring directly.
        if let text = stringForRange(element, selection.value),
           !text.isEmpty {
            return text
        }

        // 4. Slice the full value with the selected range.
        if let full = stringAttribute(element,
                                      kAXValueAttribute as CFString),
           let text = substring(full, range: selection.range),
           !text.isEmpty {
            return text
        }

        // There is a selection, but it cannot be read through AX.
        // Return nil so the caller can try a safe copy fallback.
        return nil
    }

    /// `AXSelectedTextRange` of the focused element.
    private func selectedRangeViaAX(_ element: AXUIElement)
        -> (range: CFRange, value: CFTypeRef)? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
                element,
                kAXSelectedTextRangeAttribute as CFString,
                &ref) == .success,
              let value = ref,
              CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }

        let axValue = value as! AXValue
        var range = CFRange()
        let ok = withUnsafeMutablePointer(to: &range) {
            AXValueGetValue(axValue, .cfRange, $0)
        }
        guard ok else { return nil }
        return (range, value)
    }

    /// `AXStringForRange` for a previously read selected range.
    private func stringForRange(_ element: AXUIElement,
                                _ rangeValue: CFTypeRef) -> String? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            rangeValue,
            &ref)
        guard status == .success, let value = ref else { return nil }
        return value as? String
    }

    private func stringAttribute(_ element: AXUIElement,
                                 _ name: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name, &ref) == .success,
              let value = ref else { return nil }
        return value as? String
    }

    private func substring(_ full: String, range: CFRange) -> String? {
        let ns = full as NSString
        guard range.location >= 0, range.length >= 0,
              range.location + range.length <= ns.length else {
            return nil
        }
        return ns.substring(
            with: NSRange(location: range.location, length: range.length))
    }

    /// Whether `value` contains exactly `text` at a UTF-16 location.
    private func valueContains(_ value: String,
                               at location: CFIndex,
                               text: String) -> Bool {
        let ns = value as NSString
        let length = text.utf16.count
        guard location >= 0, length >= 0,
              location + length <= ns.length else { return false }
        let sub = ns.substring(
            with: NSRange(location: location, length: length))
        return sub == text
    }

    /// Replace the current selection directly through Accessibility.
    ///
    /// This avoids the clipboard and ⌘V entirely. Some AppKit text
    /// views paste twice when a ⌘V arrives while an existing
    /// user-made selection is active; setting `AXSelectedText` is
    /// atomic and does not have that problem.
    ///
    /// The returned `selectionKept` says whether the new text was
    /// left selected. That is what makes a second double-Shift
    /// convert the same word back.
    private func replaceSelectedTextViaAX(_ text: String)
        -> (replaced: Bool, selectionKept: Bool) {
        guard let element = focusedElementViaAX() else {
            return (false, false)
        }

        let oldRange = selectedRangeViaAX(element)?.range
        let beforeValue = stringAttribute(element,
                                          kAXValueAttribute as CFString)
        let status = AXUIElementSetAttributeValue(
            element,
            kAXSelectedTextAttribute as CFString,
            text as CFTypeRef)
        guard status == .success else { return (false, false) }

        // Some apps (notably Chromium/Electron) return success for
        // AXSelectedText but do not change the document. Verify the
        // write and fall back to the marked paste path if it was
        // ignored.
        let afterValue = stringAttribute(element,
                                         kAXValueAttribute as CFString)
        let readBack = selectedTextViaAX()

        var applied = (readBack == text)
        if !applied, let old = oldRange, let after = afterValue,
           beforeValue != after,
           valueContains(after, at: old.location, text: text) {
            applied = true
        }
        guard applied else {
            InputLogger.shared.log(
                "AX write ignored -> marked paste fallback")
            return (false, false)
        }

        guard let old = oldRange else { return (true, false) }

        var newRange = CFRange(location: old.location,
                               length: text.utf16.count)
        guard let axRange = withUnsafePointer(to: &newRange, {
            AXValueCreate(.cfRange, $0)
        }) else { return (true, false) }

        let rangeStatus = AXUIElementSetAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            axRange)
        return (true, rangeStatus == .success)
    }

    private func endSimulation(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            [weak self] in
            self?.isSimulating = false
        }
    }

    /// Give the frontmost app time to consume the synthetic ⌘V before
    /// restoring the user's clipboard.
    private func schedulePasteboardRestore(
        _ snapshot: PasteboardHelper.Snapshot
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            PasteboardHelper.restore(snapshot)
        }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - About Window
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Compact native About window: app icon, name, version, and a button
/// that opens the GitHub repository page.
final class AboutWindowController: NSWindowController {

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 340),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        window.title = "About SalukaKey"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.backgroundColor = .windowBackgroundColor
        window.center()
        super.init(window: window)
        buildContent()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildContent() {
        guard let window = window,
              let content = window.contentView else { return }

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(
                equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(
                equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(
                equalTo: content.topAnchor, constant: 30),
            stack.bottomAnchor.constraint(
                lessThanOrEqualTo: content.bottomAnchor, constant: -18),
        ])

        let iconView = NSImageView()
        if let iconURL = Bundle.main.url(forResource: "AppIcon",
                                         withExtension: "icns"),
           let image = NSImage(contentsOf: iconURL) {
            iconView.image = image
        } else if let appIcon = NSApp.applicationIconImage {
            iconView.image = appIcon
        } else if let symbol = NSImage(
            systemSymbolName: "keyboard",
            accessibilityDescription: "SalukaKey") {
            iconView.image = symbol
        }
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 96).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 96).isActive = true
        stack.addArrangedSubview(iconView)
        stack.setCustomSpacing(12, after: iconView)

        let name = NSTextField(labelWithString: "SalukaKey")
        name.font = .systemFont(ofSize: 22, weight: .semibold)
        name.alignment = .center
        stack.addArrangedSubview(name)

        let shortVersion =
            Bundle.main.object(
                forInfoDictionaryKey: "CFBundleShortVersionString"
            ) as? String ?? "1.2.1"
        let version = NSTextField(labelWithString: "v\(shortVersion)")
        version.font = .systemFont(ofSize: 12)
        version.textColor = .secondaryLabelColor
        version.alignment = .center
        stack.addArrangedSubview(version)

        let subtitle = NSTextField(
            wrappingLabelWithString:
                "Automatic keyboard layout switcher for macOS")
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.alignment = .center
        subtitle.maximumNumberOfLines = 2
        stack.addArrangedSubview(subtitle)
        stack.setCustomSpacing(16, after: subtitle)

        let githubButton = NSButton(
            title: "Open on GitHub...",
            target: self,
            action: #selector(openGitHub))
        githubButton.bezelStyle = .rounded
        githubButton.controlSize = .regular
        stack.addArrangedSubview(githubButton)

        let copyright = NSTextField(labelWithString: "© 2026 SalukaKey")
        copyright.font = .systemFont(ofSize: 10)
        copyright.textColor = .tertiaryLabelColor
        copyright.alignment = .center
        stack.addArrangedSubview(copyright)
    }

    @objc private func openGitHub() {
        NSWorkspace.shared.open(kGitHubRepoURL)
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Exclusions Window
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Standard macOS-style list of applications where SalukaKey must not
/// intercept anything (not even single Shift).
final class ExclusionsWindowController: NSWindowController,
    NSTableViewDataSource, NSTableViewDelegate {

    /// Called after the persisted list changes.
    var onChange: (() -> Void)?

    private struct ExcludedApp {
        let bundleID: String
        let name: String
        let icon: NSImage
    }

    private let table = NSTableView()
    private let scrollView = NSScrollView()
    private let removeButton = NSButton()
    private var apps: [ExcludedApp] = []

    private static let bundleIDsKey = "ExcludedBundleIDs"

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 390),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false)
        window.title = "Программы исключения"
        window.isReleasedWhenClosed = false
        window.center()
        window.backgroundColor = .windowBackgroundColor
        super.init(window: window)
        buildContent()
        refresh()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // ── UI ──────────────────────────────────────────────────

    private func buildContent() {
        guard let window = window,
              let content = window.contentView else { return }

        let title = NSTextField(labelWithString: "Программы исключения")
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        title.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(title)

        let subtitle = NSTextField(
            wrappingLabelWithString:
                "SalukaKey не будет перехватывать ввод в этих приложениях — "
                + "ни автопереключение, ни двойной Shift, ни одиночный Shift.")
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.maximumNumberOfLines = 3
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(subtitle)

        let column = NSTableColumn(
            identifier: NSUserInterfaceItemIdentifier("app"))
        column.title = "Приложение"
        column.width = 500
        table.addTableColumn(column)
        table.headerView = NSTableHeaderView()
        table.delegate = self
        table.dataSource = self
        table.rowHeight = 44
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.translatesAutoresizingMaskIntoConstraints = false

        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scrollView)

        let addButton = NSButton(
            title: "+",
            target: self,
            action: #selector(addApplications))
        addButton.bezelStyle = .texturedRounded
        addButton.toolTip = "Добавить приложения"
        addButton.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(addButton)

        removeButton.title = "−"
        removeButton.target = self
        removeButton.action = #selector(removeSelectedApplication)
        removeButton.bezelStyle = .texturedRounded
        removeButton.toolTip = "Убрать выбранное приложение"
        removeButton.isEnabled = false
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(removeButton)

        let doneButton = NSButton(
            title: "Готово",
            target: self,
            action: #selector(closeWindow))
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"
        doneButton.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(doneButton)

        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(
                equalTo: content.leadingAnchor, constant: 20),
            title.topAnchor.constraint(
                equalTo: content.topAnchor, constant: 18),

            subtitle.leadingAnchor.constraint(
                equalTo: content.leadingAnchor, constant: 20),
            subtitle.trailingAnchor.constraint(
                equalTo: content.trailingAnchor, constant: -20),
            subtitle.topAnchor.constraint(
                equalTo: title.bottomAnchor, constant: 6),

            scrollView.leadingAnchor.constraint(
                equalTo: content.leadingAnchor, constant: 20),
            scrollView.trailingAnchor.constraint(
                equalTo: content.trailingAnchor, constant: -20),
            scrollView.topAnchor.constraint(
                equalTo: subtitle.bottomAnchor, constant: 14),
            scrollView.heightAnchor.constraint(equalToConstant: 235),

            addButton.leadingAnchor.constraint(
                equalTo: content.leadingAnchor, constant: 20),
            addButton.topAnchor.constraint(
                equalTo: scrollView.bottomAnchor, constant: 12),
            addButton.widthAnchor.constraint(equalToConstant: 34),
            addButton.heightAnchor.constraint(equalToConstant: 26),

            removeButton.leadingAnchor.constraint(
                equalTo: addButton.trailingAnchor, constant: 8),
            removeButton.centerYAnchor.constraint(
                equalTo: addButton.centerYAnchor),
            removeButton.widthAnchor.constraint(equalToConstant: 34),
            removeButton.heightAnchor.constraint(equalToConstant: 26),

            doneButton.trailingAnchor.constraint(
                equalTo: content.trailingAnchor, constant: -20),
            doneButton.centerYAnchor.constraint(
                equalTo: addButton.centerYAnchor),
        ])
    }

    // ── Data ────────────────────────────────────────────────

    func refresh() {
        let ids = UserDefaults.standard.stringArray(
            forKey: Self.bundleIDsKey) ?? []
        apps = ids.map { id in
            let url = NSWorkspace.shared
                .urlForApplication(withBundleIdentifier: id)
            let bundle = url.flatMap { Bundle(url: $0) }
            let name = (bundle?.object(
                forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle?.object(
                    forInfoDictionaryKey: "CFBundleName") as? String)
                ?? url?.deletingPathExtension().lastPathComponent
                ?? id
            let icon: NSImage
            if let url = url {
                icon = NSWorkspace.shared.icon(forFile: url.path)
            } else {
                icon = NSImage(named: NSImage.applicationIconName)
                    ?? NSImage()
            }
            return ExcludedApp(bundleID: id, name: name, icon: icon)
        }.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name)
                == .orderedAscending
        }
        table.reloadData()
        removeButton.isEnabled = false
    }

    private func save(_ ids: Set<String>) {
        UserDefaults.standard.set(ids.sorted(),
                                  forKey: Self.bundleIDsKey)
        refresh()
        onChange?()
    }

    // ── Actions ─────────────────────────────────────────────

    @objc private func addApplications() {
        guard let window = window else { return }
        let panel = NSOpenPanel()
        panel.title = "Выберите приложения"
        panel.message =
            "SalukaKey не будет работать в выбранных приложениях."
        panel.prompt = "Добавить"
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")

        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self = self else { return }
            var ids = Set(UserDefaults.standard.stringArray(
                forKey: Self.bundleIDsKey) ?? [])
            for url in panel.urls {
                if let id = Bundle(url: url)?.bundleIdentifier {
                    ids.insert(id)
                }
            }
            self.save(ids)
        }
    }

    @objc private func removeSelectedApplication() {
        let row = table.selectedRow
        guard row >= 0, row < apps.count else { return }
        var ids = Set(UserDefaults.standard.stringArray(
            forKey: Self.bundleIDsKey) ?? [])
        ids.remove(apps[row].bundleID)
        save(ids)
    }

    @objc private func closeWindow() {
        window?.close()
    }

    // ── Table ───────────────────────────────────────────────

    func numberOfRows(in tableView: NSTableView) -> Int {
        apps.count
    }

    func tableView(_ tableView: NSTableView,
                   viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        guard row >= 0, row < apps.count else { return nil }
        let app = apps[row]

        let cell = NSTableCellView()
        cell.identifier = NSUserInterfaceItemIdentifier("AppCell")

        let icon = NSImageView()
        icon.image = app.icon
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(icon)

        let name = NSTextField(labelWithString: app.name)
        name.font = .systemFont(ofSize: 13)
        name.lineBreakMode = .byTruncatingTail
        name.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(name)

        let bundleID = NSTextField(labelWithString: app.bundleID)
        bundleID.font = .systemFont(ofSize: 10)
        bundleID.textColor = .secondaryLabelColor
        bundleID.lineBreakMode = .byTruncatingMiddle
        bundleID.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(bundleID)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(
                equalTo: cell.leadingAnchor, constant: 6),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 26),
            icon.heightAnchor.constraint(equalToConstant: 26),

            name.leadingAnchor.constraint(
                equalTo: icon.trailingAnchor, constant: 8),
            name.trailingAnchor.constraint(
                equalTo: cell.trailingAnchor, constant: -6),
            name.topAnchor.constraint(
                equalTo: cell.centerYAnchor, constant: -15),

            bundleID.leadingAnchor.constraint(
                equalTo: name.leadingAnchor),
            bundleID.trailingAnchor.constraint(
                equalTo: cell.trailingAnchor, constant: -6),
            bundleID.topAnchor.constraint(
                equalTo: name.bottomAnchor, constant: 1),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        removeButton.isEnabled = table.selectedRow >= 0
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Word Exceptions Window
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Standard macOS-style list of whole words that must never be
/// auto-switched, and that are used as the correction target when the
/// same word is typed in the wrong layout.
final class WordExceptionsWindowController: NSWindowController,
    NSTableViewDataSource, NSTableViewDelegate {

    /// Called after the persisted list changes.
    var onChange: (() -> Void)?

    private let store: WordExceptionStore
    private let table = NSTableView()
    private let scrollView = NSScrollView()
    private let summaryLabel = NSTextField(labelWithString: "")
    private let removeButton = NSButton()
    private let clearAutoButton = NSButton()
    private let clearAllButton = NSButton()
    private var words: [String] = []

    private static let wordColumnID = NSUserInterfaceItemIdentifier("word")
    private static let sourceColumnID = NSUserInterfaceItemIdentifier("source")

    init(store: WordExceptionStore) {
        self.store = store
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 410),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false)
        window.title = "Слова-исключения"
        window.isReleasedWhenClosed = false
        window.center()
        window.backgroundColor = .windowBackgroundColor
        super.init(window: window)
        buildContent()
        refresh()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // ── UI ──────────────────────────────────────────────────

    private func buildContent() {
        guard let window = window,
              let content = window.contentView else { return }

        let title = NSTextField(labelWithString: "Слова-исключения")
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        title.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(title)

        let subtitle = NSTextField(
            wrappingLabelWithString:
                "Эти слова не будут автопереключаться. Если слово набрано "
                + "в другой раскладке, SalukaKey приведёт его к этому "
                + "написанию — но только целое слово, не часть другого.")
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.maximumNumberOfLines = 3
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(subtitle)

        summaryLabel.font = .systemFont(ofSize: 11)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(summaryLabel)

        let wordColumn = NSTableColumn(identifier: Self.wordColumnID)
        wordColumn.title = "Слово"
        wordColumn.width = 380
        table.addTableColumn(wordColumn)

        let sourceColumn = NSTableColumn(identifier: Self.sourceColumnID)
        sourceColumn.title = "Источник"
        sourceColumn.width = 140
        table.addTableColumn(sourceColumn)

        table.headerView = NSTableHeaderView()
        table.delegate = self
        table.dataSource = self
        table.rowHeight = 28
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.translatesAutoresizingMaskIntoConstraints = false

        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scrollView)

        let addButton = NSButton(
            title: "+",
            target: self,
            action: #selector(addWord))
        addButton.bezelStyle = .texturedRounded
        addButton.toolTip = "Добавить слово"
        addButton.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(addButton)

        removeButton.title = "−"
        removeButton.target = self
        removeButton.action = #selector(removeSelectedWords)
        removeButton.bezelStyle = .texturedRounded
        removeButton.toolTip = "Убрать выбранные слова"
        removeButton.isEnabled = false
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(removeButton)

        clearAutoButton.title = "Очистить авто"
        clearAutoButton.target = self
        clearAutoButton.action = #selector(clearAutoExceptions)
        clearAutoButton.bezelStyle = .rounded
        clearAutoButton.toolTip =
            "Удалить автодобавленные слова и сбросить счётчики обучения"
        clearAutoButton.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(clearAutoButton)

        clearAllButton.title = "Очистить всё"
        clearAllButton.target = self
        clearAllButton.action = #selector(clearAllExceptions)
        clearAllButton.bezelStyle = .rounded
        clearAllButton.toolTip = "Удалить все слова-исключения и счётчики"
        clearAllButton.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(clearAllButton)

        let doneButton = NSButton(
            title: "Готово",
            target: self,
            action: #selector(closeWindow))
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"
        doneButton.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(doneButton)

        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(
                equalTo: content.leadingAnchor, constant: 20),
            title.topAnchor.constraint(
                equalTo: content.topAnchor, constant: 18),

            summaryLabel.trailingAnchor.constraint(
                equalTo: content.trailingAnchor, constant: -20),
            summaryLabel.centerYAnchor.constraint(
                equalTo: title.centerYAnchor),

            subtitle.leadingAnchor.constraint(
                equalTo: content.leadingAnchor, constant: 20),
            subtitle.trailingAnchor.constraint(
                equalTo: content.trailingAnchor, constant: -20),
            subtitle.topAnchor.constraint(
                equalTo: title.bottomAnchor, constant: 6),

            scrollView.leadingAnchor.constraint(
                equalTo: content.leadingAnchor, constant: 20),
            scrollView.trailingAnchor.constraint(
                equalTo: content.trailingAnchor, constant: -20),
            scrollView.topAnchor.constraint(
                equalTo: subtitle.bottomAnchor, constant: 14),
            scrollView.heightAnchor.constraint(equalToConstant: 255),

            addButton.leadingAnchor.constraint(
                equalTo: content.leadingAnchor, constant: 20),
            addButton.topAnchor.constraint(
                equalTo: scrollView.bottomAnchor, constant: 12),
            addButton.widthAnchor.constraint(equalToConstant: 34),
            addButton.heightAnchor.constraint(equalToConstant: 26),

            removeButton.leadingAnchor.constraint(
                equalTo: addButton.trailingAnchor, constant: 8),
            removeButton.centerYAnchor.constraint(
                equalTo: addButton.centerYAnchor),
            removeButton.widthAnchor.constraint(equalToConstant: 34),
            removeButton.heightAnchor.constraint(equalToConstant: 26),

            clearAutoButton.leadingAnchor.constraint(
                equalTo: removeButton.trailingAnchor, constant: 16),
            clearAutoButton.centerYAnchor.constraint(
                equalTo: addButton.centerYAnchor),

            clearAllButton.leadingAnchor.constraint(
                equalTo: clearAutoButton.trailingAnchor, constant: 8),
            clearAllButton.centerYAnchor.constraint(
                equalTo: addButton.centerYAnchor),

            doneButton.trailingAnchor.constraint(
                equalTo: content.trailingAnchor, constant: -20),
            doneButton.centerYAnchor.constraint(
                equalTo: addButton.centerYAnchor),
        ])
    }

    // ── Data ────────────────────────────────────────────────

    func refresh() {
        words = store.sortedWords
        table.reloadData()
        summaryLabel.stringValue =
            "Всего: \(words.count) (авто: \(store.autoCount))"
        removeButton.isEnabled = false
        clearAutoButton.isEnabled = store.hasAutoOrLearningData
        clearAllButton.isEnabled = !words.isEmpty || store.hasAutoOrLearningData
    }

    // ── Actions ─────────────────────────────────────────────

    @objc private func addWord() {
        guard let window = window else { return }

        let alert = NSAlert()
        alert.messageText = "Добавить слово"
        alert.informativeText =
            "Проверка срабатывает только на целое слово."
        alert.addButton(withTitle: "Добавить")
        alert.addButton(withTitle: "Отмена")

        let field = NSTextField(frame: NSRect(x: 0, y: 0,
                                              width: 260, height: 24))
        field.placeholderString = "например, github"
        field.font = .systemFont(ofSize: 13)
        field.translatesAutoresizingMaskIntoConstraints = false

        let holder = NSView(frame: NSRect(x: 0, y: 0,
                                          width: 260, height: 28))
        holder.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            field.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
            field.heightAnchor.constraint(equalToConstant: 24),
        ])
        alert.accessoryView = holder

        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.insertWord(field.stringValue)
        }
        DispatchQueue.main.async {
            alert.window.makeFirstResponder(field)
        }
    }

    private func insertWord(_ raw: String) {
        guard store.addManual(raw) else {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains(where: { $0.isWhitespace }) {
                NSSound.beep()
            }
            return
        }
        refresh()
        onChange?()
    }

    @objc private func removeSelectedWords() {
        let rows = table.selectedRowIndexes
        guard !rows.isEmpty else { return }
        let selected = rows.compactMap { idx in
            (idx >= 0 && idx < words.count) ? words[idx] : nil
        }
        store.remove(words: selected)
        refresh()
        onChange?()
    }

    @objc private func clearAutoExceptions() {
        store.clearAutoExceptions()
        refresh()
        onChange?()
    }

    @objc private func clearAllExceptions() {
        guard let window = window else { return }
        let alert = NSAlert()
        alert.messageText = "Очистить все слова-исключения?"
        alert.informativeText =
            "Будут удалены и ручные, и автодобавленные исключения, "
            + "а также счётчики автообучения."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Очистить")
        alert.addButton(withTitle: "Отмена")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn,
                  let self = self else { return }
            self.store.clearAll()
            self.refresh()
            self.onChange?()
        }
    }

    @objc private func closeWindow() {
        window?.close()
    }

    // ── Table ───────────────────────────────────────────────

    func numberOfRows(in tableView: NSTableView) -> Int {
        words.count
    }

    func tableView(_ tableView: NSTableView,
                   viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        guard row >= 0, row < words.count else { return nil }
        let word = words[row]
        let isSourceCol = tableColumn?.identifier == Self.sourceColumnID

        let cell = NSTableCellView()
        cell.identifier = isSourceCol
            ? NSUserInterfaceItemIdentifier("SourceCell")
            : NSUserInterfaceItemIdentifier("WordCell")

        let label = NSTextField(labelWithString: "")
        if isSourceCol {
            let auto = store.isAutoLearned(word)
            label.stringValue = auto ? "Авто" : "Вручную"
            label.font = .systemFont(ofSize: 12)
            label.textColor = auto ? .controlAccentColor : .secondaryLabelColor
        } else {
            label.stringValue = word
            label.font = .systemFont(ofSize: 13)
        }
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(
                equalTo: cell.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(
                equalTo: cell.trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        removeButton.isEnabled = !table.selectedRowIndexes.isEmpty
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - C Event Tap Callback
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Global (C-linkage-compatible) function pointer for CGEvent.tapCreate.
/// It bridges into the SalukaKeyApp instance via the refcon pointer.
private func eventTapCallbackFunc(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {

    if let refcon = refcon {
        let app = Unmanaged<SalukaKeyApp>.fromOpaque(refcon)
            .takeUnretainedValue()
        if app.handleEvent(event, type: type) {
            // Consumed (e.g. the boundary key of a whole-word
            // correction). The correction events were posted already.
            return nil
        }
    }
    // Pass the event through unchanged.
    return Unmanaged.passUnretained(event)
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - Entry point
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

let app = NSApplication.shared
// Menu-bar-only app: no Dock icon, no application menu.
app.setActivationPolicy(.accessory)

let delegate = SalukaKeyApp()
app.delegate = delegate

// Keep a global reference so the C callback can reach the instance
// (belt-and-suspenders alongside the refcon pointer).
gApp = delegate

app.run()
