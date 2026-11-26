import Cocoa
import Carbon

/// Manages the optional global ⇧⌘A shortcut that opens macOS's native Screenshot & Screen Recording toolbar.
/// Disabled by default; only registers the system hotkey while enabled in settings.
final class ScreenCaptureCoordinator {
    static let hotKeySignature: OSType = 0x52435343 // 'RCSC'
    static let hotKeyID: UInt32 = 1
    static let keyCode = UInt32(kVK_ANSI_A)
    static let modifiers = UInt32(cmdKey | shiftKey)
    static let launcherBundleID = "com.apple.screenshot.launcher"
    static let fallbackLauncherPath = "/System/Applications/Utilities/Screenshot.app"

    typealias RegisterHotKeyFn = (UInt32, UInt32, inout EventHotKeyRef?) -> OSStatus
    typealias UnregisterHotKeyFn = (EventHotKeyRef) -> Void
    typealias LaunchFn = () throws -> Void

    private let installEventHandler: Bool
    private let registerHotKey: RegisterHotKeyFn
    private let unregisterHotKey: UnregisterHotKeyFn
    private let launch: LaunchFn
    private var hotKey: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private(set) var isEnabled = false
    private(set) var shortcutWarning: String?

    var isRegistered: Bool { hotKey != nil }

    init(installEventHandler: Bool = true,
         registerHotKey: RegisterHotKeyFn? = nil,
         unregisterHotKey: UnregisterHotKeyFn? = nil,
         launch: LaunchFn? = nil) {
        self.installEventHandler = installEventHandler
        self.registerHotKey = registerHotKey ?? { keyCode, modifiers, ref in
            let id = EventHotKeyID(signature: ScreenCaptureCoordinator.hotKeySignature,
                                   id: ScreenCaptureCoordinator.hotKeyID)
            return RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref)
        }
        self.unregisterHotKey = unregisterHotKey ?? { ref in
            UnregisterEventHotKey(ref)
        }
        self.launch = launch ?? Self.openSystemScreenCaptureToolbar
    }

    deinit {
        stop()
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled else {
            stop()
            return
        }
        isEnabled = true
        guard hotKey == nil else { return }
        if installEventHandler, hotKeyHandler == nil {
            var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
            let context = Unmanaged.passUnretained(self).toOpaque()
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context -> OSStatus in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                        EventParamType(typeEventHotKeyID), nil,
                                        MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                      id.signature == ScreenCaptureCoordinator.hotKeySignature,
                      id.id == ScreenCaptureCoordinator.hotKeyID else {
                    return OSStatus(eventNotHandledErr)
                }
                Unmanaged<ScreenCaptureCoordinator>.fromOpaque(context).takeUnretainedValue().handleHotKey()
                return noErr
            }, 1, &event, context, &hotKeyHandler)
            if status != noErr {
                shortcutWarning = "无法注册 ⇧⌘A 截屏快捷键，仍可从菜单栏或工具箱唤起。"
                return
            }
        }
        var ref: EventHotKeyRef?
        let result = registerHotKey(Self.keyCode, Self.modifiers, &ref)
        if result == noErr, let ref {
            hotKey = ref
            shortcutWarning = nil
        } else {
            hotKey = nil
            if let handler = hotKeyHandler {
                RemoveEventHandler(handler)
                hotKeyHandler = nil
            }
            shortcutWarning = "⇧⌘A 已被其他应用占用，请调整冲突快捷键后重试，或从菜单栏打开。"
        }
    }

    func stop() {
        isEnabled = false
        shortcutWarning = nil
        if let hotKey {
            unregisterHotKey(hotKey)
            self.hotKey = nil
        }
        if let handler = hotKeyHandler {
            RemoveEventHandler(handler)
            hotKeyHandler = nil
        }
    }

    func handleHotKey() {
        guard isEnabled else { return }
        do {
            try triggerNow()
        } catch {
            NSLog("趁手唤起截屏与录屏失败：%@", error.localizedDescription)
        }
    }

    func triggerNow() throws {
        try launch()
    }

    static func resolveSystemLauncherURL() -> URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: launcherBundleID) {
            return url
        }
        let fallback = URL(fileURLWithPath: fallbackLauncherPath, isDirectory: true)
        return FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
    }

    static func openSystemScreenCaptureToolbar() throws {
        if let appURL = resolveSystemLauncherURL() {
            let configuration = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, error in
                if let error {
                    NSLog("趁手打开系统截屏应用失败，尝试命令行回退：%@", error.localizedDescription)
                    try? runFallbackScreenCaptureProcess()
                }
            }
            return
        }
        try runFallbackScreenCaptureProcess()
    }

    private static func runFallbackScreenCaptureProcess() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-i", "-U", "-p"]
        try process.run()
    }
}
