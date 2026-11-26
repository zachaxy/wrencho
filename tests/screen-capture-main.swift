import Cocoa
import Carbon

var checks = 0
func check(_ condition: Bool, _ message: String) {
    checks += 1
    if !condition { fatalError("FAIL: " + message) }
}

check(ScreenCaptureCoordinator.keyCode == UInt32(kVK_ANSI_A), "⇧⌘A uses virtual key A (0)")
check(ScreenCaptureCoordinator.modifiers == UInt32(cmdKey | shiftKey), "⇧⌘A uses Command + Shift modifiers")
check(ScreenCaptureCoordinator.resolveSystemLauncherURL() != nil,
      "macOS Screenshot.app launcher resolves on the host system")

var registrations: [(UInt32, UInt32)] = []
var unregistrations = 0
var launches = 0
var shouldFailRegister = false
let dummyToken = UnsafeMutableRawPointer(bitPattern: 0x1234)!

let coordinator = ScreenCaptureCoordinator(
    installEventHandler: false,
    registerHotKey: { keyCode, modifiers, ref in
        registrations.append((keyCode, modifiers))
        if shouldFailRegister { return OSStatus(eventHotKeyExistsErr) }
        ref = OpaquePointer(dummyToken)
        return noErr
    },
    unregisterHotKey: { _ in
        unregistrations += 1
    },
    launch: {
        launches += 1
    }
)

check(!coordinator.isEnabled && !coordinator.isRegistered && coordinator.shortcutWarning == nil,
      "screenshot shortcut is disabled and unregistered by default")
coordinator.handleHotKey()
check(launches == 0, "disabled coordinator ignores hotkey dispatch")
coordinator.setEnabled(false)
check(registrations.isEmpty && unregistrations == 0, "disabling an already disabled coordinator is a no-op")

coordinator.setEnabled(true)
coordinator.setEnabled(true)
check(coordinator.isEnabled && coordinator.isRegistered && registrations.count == 1 && coordinator.shortcutWarning == nil,
      "enabling registers ⇧⌘A once and is idempotent")
check(registrations[0].0 == UInt32(kVK_ANSI_A) && registrations[0].1 == UInt32(cmdKey | shiftKey),
      "registered keycode and modifiers match ⇧⌘A")

coordinator.handleHotKey()
check(launches == 1, "enabled hotkey triggers the screen capture launcher")

coordinator.setEnabled(false)
check(!coordinator.isEnabled && !coordinator.isRegistered && unregistrations == 1,
      "disabling unregisters the global hotkey immediately")
coordinator.handleHotKey()
check(launches == 1, "after disabling, hotkey dispatch no longer launches screen capture")

shouldFailRegister = true
coordinator.setEnabled(true)
check(coordinator.isEnabled && !coordinator.isRegistered && coordinator.shortcutWarning != nil,
      "occupied ⇧⌘A surfaces a user-visible conflict warning without crashing")
try coordinator.triggerNow()
check(launches == 2, "manual menu/toolbox trigger still works even when global hotkey conflicts")

shouldFailRegister = false
coordinator.setEnabled(false)
check(coordinator.shortcutWarning == nil, "turning off clears stale conflict warning")
coordinator.setEnabled(true)
check(coordinator.isRegistered && coordinator.shortcutWarning == nil,
      "re-enabling after conflict resolution succeeds and clears warning")
coordinator.stop()
check(!coordinator.isEnabled && !coordinator.isRegistered && unregistrations == 2,
      "stop cleans up registration on termination")

print("PASS: \(checks) screen capture shortcut checks")
