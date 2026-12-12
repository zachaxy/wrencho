import Cocoa
import Carbon

enum InputSourceMode {
    static let english = "mode:english"
    static let pinyin = "mode:pinyin"
}

struct InputSourceOption: Equatable {
    let id: String
    let name: String
    let kind: String

    init(id: String, name: String, kind: String = "other") {
        self.id = id
        self.name = name
        self.kind = kind
    }
}

private enum SystemKeyboardSources {
    private static func string(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let value = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String
    }

    private static func bool(_ source: TISInputSource, _ key: CFString) -> Bool {
        guard let value = TISGetInputSourceProperty(source, key) else { return false }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(value).takeUnretainedValue())
    }

    private static func languages(_ source: TISInputSource) -> [String] {
        guard let value = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages) else { return [] }
        return Unmanaged<CFArray>.fromOpaque(value).takeUnretainedValue() as? [String] ?? []
    }

    private static func id(_ source: TISInputSource) -> String? {
        guard let id = string(source, kTISPropertyInputSourceID) else { return nil }
        // Some input methods expose several selectable modes under one source ID.
        if let mode = string(source, kTISPropertyInputModeID), !mode.isEmpty, mode != id {
            return id + "/" + mode
        }
        return id
    }

    private static func isKeyboardLayout(_ source: TISInputSource) -> Bool {
        string(source, kTISPropertyInputSourceType) == (kTISTypeKeyboardLayout as String)
    }

    private static func kind(_ source: TISInputSource, id: String) -> String {
        let isLayout = isKeyboardLayout(source)
        let ascii = bool(source, kTISPropertyInputSourceIsASCIICapable)
        let langs = languages(source)
        if isLayout && ascii {
            if langs.first?.lowercased().hasPrefix("en") != false || id.contains("ABC") || id.contains("US") {
                return "english"
            }
            return "other"
        }
        if !isLayout {
            let lower = id.lowercased()
            let isChinese = langs.contains(where: { $0.lowercased().hasPrefix("zh") })
                || lower.contains("pinyin") || lower.contains("wetype") || lower.contains("sogou")
                || lower.contains("rime") || lower.contains("squirrel") || lower.contains("scim")
                || lower.contains("tcim") || lower.contains("baidu") || lower.contains("qqpinyin")
                || lower.contains("iflytek")
            if isChinese {
                if lower.contains("wubi") || lower.contains(".wbx") || lower.contains("stroke")
                    || lower.contains(".wbh") || lower.contains("cangjie") || lower.contains("zhuyin") {
                    return "chinese"
                }
                return "pinyin"
            }
        }
        return "other"
    }

    private static func selectable() -> [TISInputSource] {
        let properties = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as Any,
            kTISPropertyInputSourceIsSelectCapable as String: true
        ] as CFDictionary
        return TISCreateInputSourceList(properties, false)?.takeRetainedValue() as? [TISInputSource] ?? []
    }

    static func options() -> [InputSourceOption] {
        var seen = Set<String>()
        return selectable().compactMap { source in
            guard let id = id(source), seen.insert(id).inserted else { return nil }
            return InputSourceOption(
                id: id,
                name: string(source, kTISPropertyLocalizedName) ?? id,
                kind: kind(source, id: id)
            )
        }
    }

    static func asciiLayoutID() -> String? {
        let sources = selectable()
        if let preferred = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
           let preferredID = id(preferred),
           sources.contains(where: { id($0) == preferredID }) {
            return preferredID
        }
        let opts = options()
        if let english = opts.first(where: { $0.kind == "english" })?.id {
            return english
        }
        return sources.first(where: { isKeyboardLayout($0) && bool($0, kTISPropertyInputSourceIsASCIICapable) })
            .flatMap(id)
    }

    static func resolve(_ target: String) -> String? {
        if target == InputSourceMode.english {
            return asciiLayoutID()
        }
        if target == InputSourceMode.pinyin {
            let opts = options()
            if let pinyin = opts.first(where: { $0.kind == "pinyin" })?.id { return pinyin }
            if let chinese = opts.first(where: { $0.kind == "chinese" })?.id { return chinese }
            return selectable().first(where: { !isKeyboardLayout($0) }).flatMap(id)
        }
        return target
    }

    private static var temporarilyEnabledIDs = Set<String>()
    private static let fallbackResetLayoutIDs = [
        "com.apple.keylayout.US",
        "com.apple.keylayout.British",
        "com.apple.keylayout.Australian",
        "com.apple.keylayout.Canadian"
    ]

    static func requiresASCIIBounce(_ wanted: String) -> Bool {
        guard let source = selectable().first(where: { id($0) == wanted }) else { return false }
        return !isKeyboardLayout(source)
    }

    static func current() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        return id(source)
    }

    static func select(_ wanted: String) -> Bool {
        guard let source = selectable().first(where: { id($0) == wanted }) else { return false }
        return TISSelectInputSource(source) == noErr
    }

    // Third-party Chinese IMEs (such as WeType) explicitly skip resetting their internal Shift
    // English sub-mode when TIS switches to "com.apple.keylayout.ABC", and only reset when TIS
    // switches to a non-ABC keyboard layout after their 100ms deactivateServer grace window.
    static func selectResetBounce() -> String? {
        if let existing = selectable().first(where: {
            isKeyboardLayout($0) && bool($0, kTISPropertyInputSourceIsASCIICapable)
                && id($0) != "com.apple.keylayout.ABC"
        }), let existingID = id(existing), TISSelectInputSource(existing) == noErr {
            return existingID
        }
        for candidateID in fallbackResetLayoutIDs {
            let filter = [kTISPropertyInputSourceID as String: candidateID] as CFDictionary
            guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource],
                  let source = list.first else { continue }
            let wasEnabled = bool(source, kTISPropertyInputSourceIsEnabled)
            if !wasEnabled {
                guard TISEnableInputSource(source) == noErr else { continue }
                temporarilyEnabledIDs.insert(candidateID)
            }
            if TISSelectInputSource(source) == noErr {
                return candidateID
            }
            if !wasEnabled {
                _ = TISDisableInputSource(source)
                temporarilyEnabledIDs.remove(candidateID)
            }
        }
        if let ascii = asciiLayoutID(), select(ascii) {
            return ascii
        }
        return nil
    }

    static func cleanupResetBounce() {
        guard !temporarilyEnabledIDs.isEmpty else { return }
        if let active = current(), temporarilyEnabledIDs.contains(active),
           let ascii = asciiLayoutID(), !temporarilyEnabledIDs.contains(ascii) {
            _ = select(ascii)
        }
        let ids = temporarilyEnabledIDs
        temporarilyEnabledIDs.removeAll()
        for tempID in ids {
            let filter = [kTISPropertyInputSourceID as String: tempID] as CFDictionary
            if let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource],
               let source = list.first {
                _ = TISDisableInputSource(source)
            }
        }
    }
}

final class InputSourceCoordinator {
    private struct Transition {
        let previous: String?
        let intermediates: Set<String>
        let wanted: String
        let isBouncing: Bool
        var usedResetSource: Bool
    }

    private let historyURL: URL
    private let frontmostBundleID: () -> String?
    private let currentSource: () -> String?
    private let selectSource: (String) -> Bool
    private let resolveSource: (String) -> String?
    private let asciiLayoutSource: () -> String?
    private let requiresASCIIBounce: (String) -> Bool
    private let selectResetSource: () -> String?
    private let cleanupResetSource: () -> Void
    private let nowUptime: () -> TimeInterval
    private let deactivateDelay: TimeInterval
    private let bounceDelay: TimeInterval
    private let confirmDelay: TimeInterval
    private var settings = InputSourceSettings()
    private var remembered: [String: String]
    private var activeApp: String?
    private var lastTISChangeUptime: TimeInterval = -10
    // A transition with no previous ID was already at its target on activation. In this
    // case verify once too, since the incoming text document may restore its own layout.
    private var transition: Transition?
    private var confirmation: DispatchWorkItem?
    private var started = false
    private var appObserver: NSObjectProtocol?
    private var sourceObserver: NSObjectProtocol?

    static func availableSources() -> [InputSourceOption] { SystemKeyboardSources.options() }

    convenience init() {
        self.init(
            historyURL: nil,
            frontmostBundleID: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
            currentSource: SystemKeyboardSources.current,
            selectSource: SystemKeyboardSources.select,
            resolveSource: SystemKeyboardSources.resolve,
            asciiLayoutSource: SystemKeyboardSources.asciiLayoutID,
            requiresASCIIBounce: SystemKeyboardSources.requiresASCIIBounce,
            selectResetSource: SystemKeyboardSources.selectResetBounce,
            cleanupResetSource: SystemKeyboardSources.cleanupResetBounce,
            nowUptime: { ProcessInfo.processInfo.systemUptime },
            deactivateDelay: 0.125,
            bounceDelay: 0.04,
            confirmDelay: 0.045
        )
    }

    init(historyURL: URL? = nil,
         frontmostBundleID: @escaping () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
         currentSource: @escaping () -> String? = SystemKeyboardSources.current,
         selectSource: @escaping (String) -> Bool = SystemKeyboardSources.select,
         resolveSource: @escaping (String) -> String? = { $0 },
         asciiLayoutSource: @escaping () -> String? = { nil },
         requiresASCIIBounce: @escaping (String) -> Bool = { _ in false },
         selectResetSource: @escaping () -> String? = { nil },
         cleanupResetSource: @escaping () -> Void = {},
         nowUptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         deactivateDelay: TimeInterval = 0.125,
         bounceDelay: TimeInterval = 0.04,
         confirmDelay: TimeInterval = 0.04) {
        let root = ProcessInfo.processInfo.environment["RUSTCLICK_DATA_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/RustClick")
        let url = historyURL ?? root.appendingPathComponent("input-source-history.json")
        self.historyURL = url
        self.frontmostBundleID = frontmostBundleID
        self.currentSource = currentSource
        self.selectSource = selectSource
        self.resolveSource = resolveSource
        self.asciiLayoutSource = asciiLayoutSource
        self.requiresASCIIBounce = requiresASCIIBounce
        self.selectResetSource = selectResetSource
        self.cleanupResetSource = cleanupResetSource
        self.nowUptime = nowUptime
        self.deactivateDelay = deactivateDelay
        self.bounceDelay = bounceDelay
        self.confirmDelay = confirmDelay
        if let data = try? Data(contentsOf: url), let stored = try? JSONDecoder().decode([String: String].self, from: data) {
            remembered = stored
        } else {
            remembered = [:]
        }
    }

    func start() {
        guard !started else { return }
        started = true
        refreshObservation()
    }

    func stop() {
        recordSelectedSource()
        started = false
        removeObservers()
    }

    func update(settings newSettings: InputSourceSettings) {
        let priorRule = activeApp.flatMap { settings.rules[$0] }
        settings = newSettings
        let retained = remembered.filter { settings.rules[$0.key]?.rememberLast == true }
        if retained != remembered {
            remembered = retained
            saveHistory()
        }
        guard started else { return }
        let wasObserving = appObserver != nil
        refreshObservation()
        guard wasObserving, appObserver != nil else { return }
        if frontmostBundleID() != activeApp {
            applicationActivated()
        } else if let app = activeApp {
            let rule = settings.rules[app]
            if priorRule?.defaultSourceID != rule?.defaultSourceID || priorRule?.rememberLast != rule?.rememberLast {
                endTransition()
                if let rule { apply(rule, app: app) }
            }
        }
    }

    private func refreshObservation() {
        guard settings.rules.values.contains(where: { $0.rememberLast || $0.defaultSourceID != nil }) else {
            removeObservers()
            return
        }
        guard appObserver == nil else { return }
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.applicationActivated() }
        sourceObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.lastTISChangeUptime = self.nowUptime()
            self.recordSelectedSource()
        }
        applicationActivated()
    }

    private func removeObservers() {
        if let appObserver { NSWorkspace.shared.notificationCenter.removeObserver(appObserver) }
        if let sourceObserver { DistributedNotificationCenter.default().removeObserver(sourceObserver) }
        appObserver = nil
        sourceObserver = nil
        activeApp = nil
        endTransition()
    }

    func applicationActivated() {
        guard started, appObserver != nil else { return }
        // A queued activation can already refer to a background app. Always read the live owner.
        let app = frontmostBundleID()
        guard activeApp != app else { return }
        activeApp = app
        endTransition()
        if let app, let rule = settings.rules[app] { apply(rule, app: app) }
    }

    private func apply(_ rule: InputSourceRule, app: String) {
        guard rule.rememberLast || rule.defaultSourceID != nil else { return }
        let last = rule.rememberLast ? remembered[app] : nil
        let current = currentSource()
        var rawCandidates = [String]()
        if let last { rawCandidates.append(last) }
        if let fallback = rule.defaultSourceID, fallback != last { rawCandidates.append(fallback) }
        var candidates = [String]()
        for raw in rawCandidates {
            if let resolved = resolveSource(raw), !candidates.contains(resolved) {
                candidates.append(resolved)
            }
        }
        for wanted in candidates {
            guard frontmostBundleID() == app else { return }
            if requiresASCIIBounce(wanted), let ascii = asciiLayoutSource(), ascii != wanted {
                if beginCJKVActivation(wanted: wanted, ascii: ascii, current: current, for: app) {
                    return
                }
            }
            if current == wanted {
                remember(wanted, for: app)
                transition = Transition(previous: nil, intermediates: [], wanted: wanted,
                                        isBouncing: false, usedResetSource: false)
                confirmSelection(for: app, allowRetry: true)
                return
            }
            transition = Transition(previous: current, intermediates: [], wanted: wanted,
                                    isBouncing: false, usedResetSource: false)
            if selectSource(wanted) {
                lastTISChangeUptime = nowUptime()
                if currentSource() == wanted { remember(wanted, for: app) }
                confirmSelection(for: app, allowRetry: true)
                return
            }
            endTransition()
        }
        if let current { remember(current, for: app) }
    }

    private func endTransition() {
        confirmation?.cancel()
        confirmation = nil
        let shouldCleanup = transition?.usedResetSource == true
        transition = nil
        if shouldCleanup {
            cleanupResetSource()
        }
    }

    // Reliable CJKV Pinyin activation:
    // - If an IME is currently active (or deactivated < deactivateDelay ago), first switch to
    //   the enabled ASCII layout (ABC) and wait deactivateDelay (>100ms) so the IME's
    //   deactivateServer defer clears currentInputController and its 100ms TIS throttle expires.
    // - Then briefly select a non-ABC ASCII layout (e.g. U.S.) so WeType's
    //   syncInputSourceActiveState runs InputMode.resetInputMode() (clearing Shift-English mode).
    // - Finally select the target IME after bounceDelay and disable any temporary reset layout.
    private func beginCJKVActivation(wanted: String, ascii: String, current: String?, for app: String) -> Bool {
        let now = nowUptime()
        let imeCurrentlyActive = current.map(requiresASCIIBounce) ?? false
        let recentTISChange = now - lastTISChangeUptime
        if imeCurrentlyActive || recentTISChange < deactivateDelay {
            let waitTime: TimeInterval
            if imeCurrentlyActive {
                guard selectSource(ascii) else { return false }
                lastTISChangeUptime = nowUptime()
                waitTime = deactivateDelay
            } else {
                if current != ascii {
                    guard selectSource(ascii) else { return false }
                    lastTISChangeUptime = nowUptime()
                    waitTime = deactivateDelay
                } else {
                    waitTime = max(0.01, deactivateDelay - recentTISChange)
                }
            }
            var intermediates: Set<String> = [ascii]
            if let current { intermediates.insert(current) }
            transition = Transition(previous: current, intermediates: intermediates, wanted: wanted,
                                    isBouncing: true, usedResetSource: false)
            scheduleResetStep(wanted: wanted, ascii: ascii, for: app, after: waitTime, allowDeactivateRetry: true)
            return true
        }
        return performResetStep(wanted: wanted, ascii: ascii, previous: current,
                                existingIntermediates: current.map { [$0] } ?? [], for: app)
    }

    private func scheduleResetStep(wanted: String, ascii: String, for app: String,
                                   after delay: TimeInterval, allowDeactivateRetry: Bool) {
        let task = DispatchWorkItem { [weak self] in
            guard let self, let pending = self.transition,
                  pending.isBouncing, pending.wanted == wanted else { return }
            guard self.activeApp == app, self.frontmostBundleID() == app else {
                self.endTransition()
                return
            }
            // If macOS per-document auto-switch restored an IME during the deactivate window,
            // deactivate to ASCII once more so currentInputController finishes clearing.
            if allowDeactivateRetry, let live = self.currentSource(), self.requiresASCIIBounce(live),
               self.selectSource(ascii) {
                self.lastTISChangeUptime = self.nowUptime()
                self.scheduleResetStep(wanted: wanted, ascii: ascii, for: app,
                                       after: self.deactivateDelay, allowDeactivateRetry: false)
                return
            }
            if !self.performResetStep(wanted: wanted, ascii: ascii, previous: pending.previous,
                                      existingIntermediates: pending.intermediates, for: app) {
                self.endTransition()
            }
        }
        confirmation = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    private func performResetStep(wanted: String, ascii: String, previous: String?,
                                  existingIntermediates: Set<String>, for app: String) -> Bool {
        var intermediates = existingIntermediates
        intermediates.insert(ascii)
        let resetID = selectResetSource()
        let usedReset = resetID != nil
        if let resetID {
            intermediates.insert(resetID)
            lastTISChangeUptime = nowUptime()
        } else if currentSource() != ascii {
            guard selectSource(ascii) else { return false }
            lastTISChangeUptime = nowUptime()
        }
        transition = Transition(previous: previous, intermediates: intermediates, wanted: wanted,
                                isBouncing: true, usedResetSource: usedReset)
        let task = DispatchWorkItem { [weak self] in
            guard let self, let pending = self.transition,
                  pending.isBouncing, pending.wanted == wanted else { return }
            guard self.activeApp == app, self.frontmostBundleID() == app else {
                self.endTransition()
                return
            }
            let ok = self.selectSource(wanted)
            self.lastTISChangeUptime = self.nowUptime()
            if pending.usedResetSource {
                self.cleanupResetSource()
            }
            self.transition = Transition(previous: ascii, intermediates: pending.intermediates,
                                         wanted: wanted, isBouncing: false, usedResetSource: false)
            if ok {
                if self.currentSource() == wanted { self.remember(wanted, for: app) }
                self.confirmSelection(for: app, allowRetry: true)
            } else {
                self.endTransition()
            }
        }
        confirmation = task
        DispatchQueue.main.asyncAfter(deadline: .now() + bounceDelay, execute: task)
        return true
    }

    private func confirmSelection(for app: String, allowRetry: Bool) {
        // Document activation and TIS selection can both succeed and then the IME rolls
        // back to the outgoing layout. Recheck after activation settles, and retry once
        // only for that same layout and foreground app. A third selection belongs to the user.
        let task = DispatchWorkItem { [weak self] in
            guard let self, let pending = self.transition, !pending.isBouncing else { return }
            guard self.activeApp == app, self.frontmostBundleID() == app else {
                self.endTransition()
                return
            }
            let observed = self.currentSource()
            let reverted = observed != pending.wanted && (
                pending.previous == nil || observed == pending.previous
                    || (observed.map { pending.intermediates.contains($0) } ?? false)
            )
            if allowRetry, reverted, self.selectSource(pending.wanted) {
                self.lastTISChangeUptime = self.nowUptime()
                self.confirmSelection(for: app, allowRetry: false)
                return
            }
            self.endTransition()
            // A refused retry is not a user's choice. Keep the saved source for the
            // next visit; subsequent manual input-source notifications still take effect.
            if !reverted, let observed { self.remember(observed, for: app) }
        }
        confirmation = task
        DispatchQueue.main.asyncAfter(deadline: .now() + confirmDelay, execute: task)
    }

    func recordSelectedSource() {
        // The system may have applied an incoming document's keyboard before our app-activation
        // callback. Reading a source on departure would save that keyboard for the outgoing app.
        guard let app = activeApp, settings.rules[app]?.rememberLast == true,
              frontmostBundleID() == app, let source = currentSource() else { return }
        if let pending = transition {
            if pending.isBouncing {
                if source == pending.previous || pending.intermediates.contains(source) { return }
                if source != pending.wanted { endTransition() }
            } else {
                if source != pending.wanted && (
                    pending.previous == nil || source == pending.previous || pending.intermediates.contains(source)
                ) { return }
                if source != pending.wanted { endTransition() }
            }
        }
        remember(source, for: app)
    }

    private func remember(_ source: String, for app: String) {
        guard settings.rules[app]?.rememberLast == true, frontmostBundleID() == app,
              remembered[app] != source else { return }
        remembered[app] = source
        saveHistory()
    }

    private func saveHistory() {
        do {
            if remembered.isEmpty {
                if FileManager.default.fileExists(atPath: historyURL.path) { try FileManager.default.removeItem(at: historyURL) }
            } else {
                try FileManager.default.createDirectory(at: historyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(remembered).write(to: historyURL, options: .atomic)
            }
        } catch {
            NSLog("趁手无法保存应用输入法记录：%@", error.localizedDescription)
        }
    }
}
