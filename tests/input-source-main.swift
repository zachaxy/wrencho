import Foundation

let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rightclick-keyboard-" + UUID().uuidString)
let history = directory.appendingPathComponent("history.json")
defer { try? FileManager.default.removeItem(at: directory) }

var front: String? = "chat"
var source: String? = "FR"
var installed: Set<String> = ["EN", "JP", "ZH", "FR"]
var attempts = [String]()
var delayedSelection = false
var checks = 0

func check(_ value: Bool, _ message: String) {
    checks += 1
    if !value { fatalError(message) }
}
func rule(_ app: String, _ source: String?, remember: Bool = false) -> InputSourceRule {
    InputSourceRule(bundleID: app, name: app, defaultSourceID: source, rememberLast: remember, forceEnglishPunctuation: false)
}
func runtime() -> InputSourceCoordinator {
    InputSourceCoordinator(historyURL: history, frontmostBundleID: { front }, currentSource: { source }, selectSource: {
        attempts.append($0)
        guard installed.contains($0) else { return false }
        if !delayedSelection { source = $0 }
        return true
    })
}

var coordinator = runtime()
coordinator.start()
check(attempts.isEmpty && !FileManager.default.fileExists(atPath: history.path), "empty configuration is inactive")
var settings = InputSourceSettings(rules: ["chat": rule("chat", "ZH", remember: true), "term": rule("term", "EN")])
coordinator.update(settings: settings)
check(source == "ZH" && attempts == ["ZH"], "first visit uses the configured fallback")
source = "JP"
coordinator.recordSelectedSource()
settings.rules["chat"]?.forceEnglishPunctuation = true
coordinator.update(settings: settings)
coordinator.applicationActivated()
check(source == "JP" && attempts == ["ZH"], "unrelated edits and duplicate activations preserve manual selections")
front = "term"
source = "EN"
coordinator.recordSelectedSource() // Source notification can precede the pending workspace activation.
coordinator.applicationActivated()
source = "FR"
coordinator.recordSelectedSource()
front = "chat"
delayedSelection = true
coordinator.applicationActivated()
coordinator.recordSelectedSource()
check(attempts.last == "JP", "a late cross-app notification cannot replace the chat's remembered source")
let delayedHistory = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: history))
check(delayedHistory["chat"] == "JP", "an old source during a delayed TIS selection cannot overwrite memory")
delayedSelection = false
source = "JP"
coordinator.recordSelectedSource()
front = "other"
coordinator.applicationActivated()
check(source == "JP", "unconfigured applications leave the active source alone")
front = "term"
coordinator.applicationActivated()
check(source == "EN", "an app without memory always returns to its configured default")

front = "chat"
coordinator.applicationActivated()
source = "FR" // A final source notification may still be outstanding at shutdown.
coordinator.stop()
attempts.removeAll()
source = "EN"
coordinator = runtime()
coordinator.update(settings: settings)
coordinator.start()
check(source == "FR" && attempts == ["FR"], "last confirmed selection survives process restart")
front = "other"
coordinator.applicationActivated()
source = "JP"
installed.remove("FR")
attempts.removeAll()
front = "chat"
coordinator.applicationActivated()
check(source == "ZH" && attempts == ["FR", "ZH"], "unavailable remembered source falls back to enabled default")
settings.rules["chat"]?.rememberLast = false
coordinator.update(settings: settings)
check(!FileManager.default.fileExists(atPath: history.path), "turning off the last memory rule clears its durable history")
settings.rules["chat"] = rule("chat", nil, remember: true)
source = "JP"
coordinator.update(settings: settings)
front = "term"
coordinator.applicationActivated()
front = "chat"
coordinator.applicationActivated()
check(source == "JP", "remember-only rules restore even with no default")
settings.rules.removeValue(forKey: "chat")
coordinator.update(settings: settings)
check(!FileManager.default.fileExists(atPath: history.path), "removing a rule clears its durable history")
source = "ZH"
front = "term"
coordinator.applicationActivated()
front = "chat"
coordinator.applicationActivated()
check(source == "EN", "a removed rule does not switch input sources")
settings.rules["chat"] = rule("chat", "missing")
source = "JP"
coordinator.update(settings: settings)
check(source == "JP", "missing default leaves current source alone")
settings.rules["chat"] = rule("chat", nil)
settings.rules["term"] = nil
settings.rules["chat"]?.forceEnglishPunctuation = true
coordinator.update(settings: settings)
attempts.removeAll()
front = "term"
coordinator.applicationActivated()
coordinator.stop()
check(attempts.isEmpty && !FileManager.default.fileExists(atPath: history.path), "punctuation-only configuration does not change or persist input sources")

// A text document can restore its own layout immediately after the workspace activation.
front = "chat"
source = "JP"
settings = InputSourceSettings(rules: ["chat": rule("chat", "JP", remember: true)])
coordinator = runtime()
coordinator.update(settings: settings)
coordinator.start()
source = "EN"
coordinator.recordSelectedSource()
func settle() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15)) }
settle()
check(source == "JP" && attempts == ["JP"], "rollbacks are corrected even when the target was already selected on activation")
source = "EN"
coordinator.recordSelectedSource()
settle()
check(source == "EN" && attempts == ["JP"], "after verification the user's selection takes effect")
front = "other"
coordinator.applicationActivated()
source = "ZH"
front = "chat"
coordinator.applicationActivated()
source = "ZH"
coordinator.recordSelectedSource()
front = "other"
coordinator.applicationActivated()
let before = attempts
settle()
check(source == "ZH" && attempts == before, "a delayed retry cannot change the next application's keyboard")
coordinator.stop()

// Semantic Pinyin/English modes & real WeType CJKV activation model:
// - Selecting "ABC" starts a deactivate grace period (clearing imeControllerActive after deactivateDelay),
//   but "ABC" itself NEVER resets imeInternalEnglish (mirrors WeType's kSysEngInputSourceID check).
// - Only selecting a non-ABC layout ("US") AFTER imeControllerActive == false resets imeInternalEnglish = false,
//   and cleanupResetSource must always disable temporary "US".
try? FileManager.default.removeItem(at: history)
var imeInternalEnglish = true
var imeControllerActive = true
var usTemporarilyEnabled = false
installed = ["ABC", "WETYPE"]
attempts.removeAll()
front = "antigravity"
source = "WETYPE" // Already on WeType, stuck in internal Shift-English mode!

func bounceRuntime() -> InputSourceCoordinator {
    InputSourceCoordinator(
        historyURL: history,
        frontmostBundleID: { front },
        currentSource: { source },
        selectSource: { target in
            attempts.append(target)
            guard installed.contains(target) else { return false }
            let previous = source
            source = target
            if target == "WETYPE" {
                imeControllerActive = true
            } else if previous == "WETYPE" {
                // Mirrors WeType's 100ms deactivateServer defer clearing G.currentInputController
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                    if source != "WETYPE" { imeControllerActive = false }
                }
            }
            // Note: switching to "ABC" intentionally does NOT clear imeInternalEnglish!
            if target != "WETYPE" && target != "ABC" && !imeControllerActive {
                imeInternalEnglish = false
            }
            return true
        },
        resolveSource: { target in
            if target == InputSourceMode.english { return "ABC" }
            if target == InputSourceMode.pinyin { return "WETYPE" }
            return target
        },
        asciiLayoutSource: { "ABC" },
        requiresASCIIBounce: { $0 == "WETYPE" },
        selectResetSource: {
            usTemporarilyEnabled = true
            installed.insert("US")
            attempts.append("US")
            source = "US"
            if !imeControllerActive {
                imeInternalEnglish = false
            }
            return "US"
        },
        cleanupResetSource: {
            if source == "US" { source = "ABC" }
            installed.remove("US")
            usTemporarilyEnabled = false
        },
        deactivateDelay: 0.035,
        bounceDelay: 0.02,
        confirmDelay: 0.02
    )
}

coordinator = bounceRuntime()
settings = InputSourceSettings(rules: [
    "chatgpt": rule("chatgpt", InputSourceMode.pinyin, remember: true),
    "iterm": rule("iterm", InputSourceMode.english)
])
coordinator.update(settings: settings)
coordinator.start()

// Case 1: Antigravity (WeType + Shift-English) -> ChatGPT (Pinyin).
front = "chatgpt"
coordinator.applicationActivated()
check(source == "ABC" && imeInternalEnglish, "stage 1 deactivates WeType to ABC while waiting for controller teardown")
coordinator.recordSelectedSource() // Intermediate TIS notifications must NOT overwrite remembered state.
settle()
check(source == "WETYPE" && !imeInternalEnglish && !usTemporarilyEnabled && attempts == ["ABC", "US", "WETYPE"],
      "stage 2 pulses non-ABC US layout after teardown to reset Shift-English, activates WeType in Pinyin, and cleans up US")
let bounceHistory = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: history))
check(bounceHistory["chatgpt"] == "WETYPE", "intermediate ABC/US transitions do not pollute remembered source")

// Case 2: Switching to iTerm switches immediately to English layout without bounce delay.
attempts.removeAll()
front = "iterm"
coordinator.applicationActivated()
check(source == "ABC" && attempts == ["ABC"], "English mode switches directly to ASCII keyboard layout")
settle()

// Case 3: Coming from iTerm (already on ABC past deactivateDelay) skips stage 1 and resets directly via US -> WETYPE.
imeInternalEnglish = true
attempts.removeAll()
front = "chatgpt"
coordinator.applicationActivated()
check(source == "US" && !imeInternalEnglish && usTemporarilyEnabled, "when IME is already inactive, US reset pulse runs immediately")
coordinator.recordSelectedSource()
settle()
check(source == "WETYPE" && !imeInternalEnglish && !usTemporarilyEnabled && attempts == ["US", "WETYPE"],
      "fast path from ABC resets Shift-English and cleans up temporary US layout")

// Case 4: Mid-bounce app switch cancels pending CJKV selection AND cleans up temporary US layout.
attempts.removeAll()
imeInternalEnglish = true
front = "iterm"
coordinator.applicationActivated()
settle()
attempts.removeAll()
front = "chatgpt"
coordinator.applicationActivated()
check(source == "US" && usTemporarilyEnabled, "reset pulse started for ChatGPT")
front = "other"
coordinator.applicationActivated()
settle()
check(source == "ABC" && !usTemporarilyEnabled && attempts == ["US"],
      "leaving the app mid-bounce cancels delayed IME selection and disables temporary US layout")

// Case 5: Premature document auto-restore to WETYPE during stage 1 retries deactivation so Shift-English still resets.
imeInternalEnglish = true
front = "antigravity"
source = "WETYPE"
imeControllerActive = true
coordinator.applicationActivated()
attempts.removeAll()
front = "chatgpt"
coordinator.applicationActivated()
source = "WETYPE"
imeControllerActive = true // Simulate macOS per-document auto-switch restoring WETYPE prematurely
RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
check(source == "WETYPE" && !imeInternalEnglish && !usTemporarilyEnabled,
      "premature document restore re-deactivates once and still guarantees Pinyin mode")
coordinator.stop()

print("PASS: \(checks) per-app input source checks")
