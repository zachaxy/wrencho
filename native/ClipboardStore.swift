import Cocoa
import CryptoKit
import ImageIO
import SQLite3
import Vision

private let SQLITE_TRANSIENT_BRIDGE = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum ClipboardSQLiteBridge {
    static let tombstoneVersion = 2

    static func bindUTF8(_ stmt: OpaquePointer?, index: Int32, _ text: String) throws {
        let utf8 = Array(text.utf8)
        let rc: Int32
        if utf8.isEmpty {
            var empty: CChar = 0
            rc = sqlite3_bind_text(stmt, index, &empty, 0, SQLITE_TRANSIENT_BRIDGE)
        } else {
            rc = utf8.withUnsafeBufferPointer { buf in
                buf.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buf.count) { ptr in
                    sqlite3_bind_text(stmt, index, ptr, Int32(buf.count), SQLITE_TRANSIENT_BRIDGE)
                }
            }
        }
        guard rc == SQLITE_OK else {
            throw NSError(domain: "RightClick.Clipboard", code: Int(rc),
                          userInfo: [NSLocalizedDescriptionKey: "剪贴板数据库参数绑定失败（\(rc)）。"])
        }
    }

    static func bindData(_ stmt: OpaquePointer?, index: Int32, _ data: Data) throws {
        let rc: Int32
        if data.isEmpty {
            var empty: UInt8 = 0
            rc = sqlite3_bind_blob(stmt, index, &empty, 0, SQLITE_TRANSIENT_BRIDGE)
        } else {
            rc = data.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(data.count), SQLITE_TRANSIENT_BRIDGE)
            }
        }
        guard rc == SQLITE_OK else {
            throw NSError(domain: "RightClick.Clipboard", code: Int(rc),
                          userInfo: [NSLocalizedDescriptionKey: "剪贴板二进制元数据绑定失败（\(rc)）。"])
        }
    }

    /// Reads exact byte count from SQLite so embedded U+0000 bytes are never truncated.
    static func columnUTF8(_ stmt: OpaquePointer?, _ col: Int32) -> String {
        let byteCount = Int(sqlite3_column_bytes(stmt, col))
        guard byteCount > 0, let raw = sqlite3_column_text(stmt, col) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: raw, count: byteCount), as: UTF8.self)
    }

    static func columnData(_ stmt: OpaquePointer?, _ col: Int32) -> Data {
        let byteCount = Int(sqlite3_column_bytes(stmt, col))
        guard byteCount > 0, let raw = sqlite3_column_blob(stmt, col) else { return Data() }
        return Data(bytes: raw, count: byteCount)
    }

    static func valueUTF8(_ val: OpaquePointer?) -> String {
        let byteCount = Int(sqlite3_value_bytes(val))
        guard byteCount > 0, let raw = sqlite3_value_text(val) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: raw, count: byteCount), as: UTF8.self)
    }

    /// Registers exact `Foundation.String.localizedCaseInsensitiveContains` across the 5 searchable fields
    /// (`title`, `text`, `ocr_text`, `source_app`, `source_bundle_id`) against one search term,
    /// preserving embedded U+0000 bytes and full ICU collation (`Straße/STRASSE`, `ﬁsh/FISH`, `İ/i`, CJK).
    @discardableResult
    static func registerLocalizedMatchFunction(_ db: OpaquePointer?) -> Bool {
        guard let db else { return false }
        let rc = sqlite3_create_function(
            db,
            "rc_loc_match",
            6,
            SQLITE_UTF8 | SQLITE_DETERMINISTIC,
            nil,
            { ctx, argc, argv in
                guard argc == 6, let argv else {
                    sqlite3_result_int(ctx, 0)
                    return
                }
                let term = ClipboardSQLiteBridge.valueUTF8(argv[5])
                if term.isEmpty {
                    sqlite3_result_int(ctx, 1)
                    return
                }
                // Check short metadata fields first to avoid decoding 100+ KiB body columns when title/app already matches.
                for idx in [0, 3, 4, 1, 2] {
                    let field = ClipboardSQLiteBridge.valueUTF8(argv[idx])
                    if !field.isEmpty && field.localizedCaseInsensitiveContains(term) {
                        sqlite3_result_int(ctx, 1)
                        return
                    }
                }
                sqlite3_result_int(ctx, 0)
            },
            nil,
            nil
        )
        return rc == SQLITE_OK
    }

    static func readPragmaInt(_ db: OpaquePointer?, _ name: String) -> Int32? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA \(name);", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int(stmt, 0)
    }

    static func isValidTombstoneData(_ data: Data) -> Bool {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = obj["version"] as? Int else {
            return false
        }
        return version == tombstoneVersion
    }

    static func makeTombstoneData() -> Data {
        Data("{\"version\":\(tombstoneVersion)}".utf8)
    }

    static func isEmptyPlaceholderDatabase(at dbURL: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dbURL.path) else { return false }
        let dbSize = (try? fm.attributesOfItem(atPath: dbURL.path)[.size] as? NSNumber)?.int64Value ?? -1
        guard dbSize == 0 else { return false }
        let walSize = (try? fm.attributesOfItem(atPath: dbURL.path + "-wal")[.size] as? NSNumber)?.int64Value ?? 0
        return walSize == 0
    }
}

struct ClipboardRepresentation: Codable {
    var type: String
    var data: Data
}

struct ClipboardEntry: Codable, Identifiable {
    var id: String
    var contentVersion: UInt64
    var title: String
    var text: String
    var kind: String
    var sourceApp: String
    var sourceBundleID: String
    var createdAt: Date
    var updatedAt: Date
    var pinboardIDs: [String]
    var ocrText: String
    var fingerprint: String

    init(id: String, contentVersion: UInt64 = 1, title: String, text: String, kind: String,
         sourceApp: String, sourceBundleID: String, createdAt: Date, updatedAt: Date,
         pinboardIDs: [String], ocrText: String, fingerprint: String) {
        self.id = id
        self.contentVersion = contentVersion
        self.title = title
        self.text = text
        self.kind = kind
        self.sourceApp = sourceApp
        self.sourceBundleID = sourceBundleID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.pinboardIDs = pinboardIDs
        self.ocrText = ocrText
        self.fingerprint = fingerprint
    }

    enum CodingKeys: String, CodingKey {
        case id, contentVersion, title, text, kind, sourceApp, sourceBundleID
        case createdAt, updatedAt, pinboardIDs, ocrText, fingerprint
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        contentVersion = try c.decodeIfPresent(UInt64.self, forKey: .contentVersion) ?? 1
        title = try c.decode(String.self, forKey: .title)
        text = try c.decode(String.self, forKey: .text)
        kind = try c.decode(String.self, forKey: .kind)
        sourceApp = try c.decode(String.self, forKey: .sourceApp)
        sourceBundleID = try c.decode(String.self, forKey: .sourceBundleID)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        pinboardIDs = try c.decode([String].self, forKey: .pinboardIDs)
        ocrText = try c.decode(String.self, forKey: .ocrText)
        fingerprint = try c.decode(String.self, forKey: .fingerprint)
    }
}

struct ClipboardPinboard: Codable, Identifiable {
    var id: String
    var name: String
    var color: String? = nil
    var itemOrder: [String]? = nil
}

struct ClipboardShortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32
    var label: String
}

struct ClipboardSettings: Codable {
    var enabled = false
    var paused = false
    var retentionDays = 30
    var ignoredBundleIDs = ["com.agilebits.onepassword7", "com.1password.1password", "com.bitwarden.desktop", "com.apple.Passwords", "com.lastpass.LastPass"]
    var ignoredPatterns = [String]()
    var hideInScreenCapture = true
    var mcpEnabled = false
    var mcpIncludeHistory = false
    var shortcuts: [String: ClipboardShortcut]? = nil
    var pasteAsPlainText: Bool? = nil
    var pausedUntil: Date? = nil
    var didPromptAccessibilityPaste: Bool? = nil
}

struct LegacyClipboardStateV1: Codable {
    var version = 1
    var entries = [ClipboardEntry]()
    var pinboards = [ClipboardPinboard]()
    var settings = ClipboardSettings()
}

private struct OCRTaskToken: Equatable {
    let contentVersion: UInt64
    let attemptID: UUID
}

/// Primary clipboard history store backed by SQLite WAL (`clipboard.sqlite`) with external binary payloads
/// (`payloads/<id>.plist`) and automatic one-way migration from legacy `v1` `state.json`.
final class ClipboardStore {
    let directory: URL
    static let maximumCaptureBytes = 32 * 1024 * 1024

    private var db: OpaquePointer?
    private var nextSortSeq: Int64 = 1
    private var entrySeqByID = [String: Int64]()
    private var state = LegacyClipboardStateV1()
    private var compiledIgnoredRegexes = [NSRegularExpression]()
    private var readable = true
    private var storagePrepared = false

    private var monitoringRequested = false
    private var timer: Timer?
    private var resumeTimer: Timer?
    private var activationObserver: NSObjectProtocol?
    private var activeAppName = "未知应用"
    private var activeBundleID = ""
    private let monitorPasteboard: NSPasteboard
    private var changeCount: Int
    private var failedCaptureCount: Int?

    private let ocrQueue = DispatchQueue(label: "dev.rustclick.clipboard.ocr", qos: .utility)
    private var pendingOCR = [String: OCRTaskToken]()

    private let searchQueue = DispatchQueue(label: "dev.rustclick.clipboard.search", qos: .userInteractive)
    private let searchLock = NSLock()
    private var searchDB: OpaquePointer?
    private var searchGeneration: UInt64 = 0

    private var lastExpirationCheck = Date.distantPast
    private(set) var lastError: String?
    var onChange: (() -> Void)?
    var onCapture: ((ClipboardEntry) -> Void)?
    var onCaptureWithChangeCount: ((ClipboardEntry, Int) -> Void)?

    var databaseURL: URL { directory.appendingPathComponent("clipboard.sqlite") }
    var legacyIndexURL: URL { directory.appendingPathComponent("state.json") }
    var migrationBackupURL: URL {
        directory.appendingPathComponent("migration-backup", isDirectory: true)
            .appendingPathComponent("state-v1.json")
    }

    var isCapturePollingActive: Bool { timer != nil }
    var totalEntryCount: Int { state.entries.count }

    var entries: [ClipboardEntry] {
        guard settings.retentionDays > 0 else { return state.entries }
        let oldest = Date().addingTimeInterval(-Double(settings.retentionDays) * 86400)
        return state.entries.filter { !$0.pinboardIDs.isEmpty || $0.updatedAt >= oldest }
    }
    var pinboards: [ClipboardPinboard] { state.pinboards }
    var settings: ClipboardSettings { state.settings }

    init(directory: URL? = nil, monitorPasteboard: NSPasteboard = .general) {
        self.monitorPasteboard = monitorPasteboard
        self.changeCount = monitorPasteboard.changeCount
        let root = ProcessInfo.processInfo.environment["RUSTCLICK_DATA_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/RustClick")
        self.directory = directory ?? root.appendingPathComponent("clipboard", isDirectory: true)

        let fm = FileManager.default
        var hasDB = fm.fileExists(atPath: databaseURL.path)
        let hasLegacy = fm.fileExists(atPath: legacyIndexURL.path)
        if hasDB, ClipboardSQLiteBridge.isEmptyPlaceholderDatabase(at: databaseURL) {
            let legacyIsTombstone = hasLegacy
                && (try? Data(contentsOf: legacyIndexURL)).map(ClipboardSQLiteBridge.isValidTombstoneData) == true
            if !legacyIsTombstone {
                for suffix in ["", "-wal", "-shm"] {
                    try? fm.removeItem(atPath: databaseURL.path + suffix)
                }
                hasDB = false
            }
        }
        guard hasDB || hasLegacy else { return }

        do {
            if hasDB {
                if hasLegacy {
                    let marker = try Data(contentsOf: legacyIndexURL)
                    guard ClipboardSQLiteBridge.isValidTombstoneData(marker) else {
                        throw error("剪贴板索引状态冲突或已损坏。")
                    }
                }
                try openDatabaseAndLoad()
            } else {
                try migrateLegacyV1File()
            }
            compiledIgnoredRegexes = try Self.compilePatterns(state.settings.ignoredPatterns)
        } catch {
            closeDatabases()
            readable = false
            state = LegacyClipboardStateV1()
            compiledIgnoredRegexes = []
            lastError = "剪贴板资料无法读取，原文件已保留，未覆盖：\(error.localizedDescription)"
        }
    }

    deinit {
        stopMonitoring()
        closeDatabases()
    }

    private func closeDatabases() {
        searchLock.lock()
        if let sdb = searchDB {
            sqlite3_interrupt(sdb)
            sqlite3_close_v2(sdb)
            searchDB = nil
        }
        searchLock.unlock()
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
    }

    private static func error(_ message: String) -> NSError {
        NSError(domain: "RightClick.Clipboard", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func error(_ message: String) -> NSError {
        Self.error(message)
    }

    private static func compilePatterns(_ patterns: [String]) throws -> [NSRegularExpression] {
        var out = [NSRegularExpression]()
        out.reserveCapacity(patterns.count)
        for pattern in patterns {
            guard !pattern.isEmpty else { throw error("忽略规则不能是空的正则表达式。") }
            do { out.append(try NSRegularExpression(pattern: pattern)) }
            catch { throw Self.error("无效的忽略规则：\(pattern)") }
        }
        return out
    }

    private func payloadURL(_ id: String) throws -> URL {
        guard UUID(uuidString: id) != nil else { throw error("无效的剪贴板条目标识。") }
        return directory.appendingPathComponent("payloads", isDirectory: true).appendingPathComponent(id + ".plist")
    }

    private func prepareStorage() throws {
        guard readable else { throw error(lastError ?? "剪贴板资料不可写入。") }
        let fm = FileManager.default
        let payloadsDir = directory.appendingPathComponent("payloads", isDirectory: true)
        if !storagePrepared || !fm.fileExists(atPath: directory.path) || !fm.fileExists(atPath: payloadsDir.path) {
            for url in [directory, payloadsDir] {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
                    throw error("剪贴板存储目录无效：\(url.lastPathComponent)")
                }
                try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            }
            storagePrepared = true
        }
    }

    private func applyPrivateFilePermissions(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    private func applySQLiteFilePermissions() {
        for suffix in ["", "-wal", "-shm"] {
            let url = URL(fileURLWithPath: databaseURL.path + suffix)
            applyPrivateFilePermissions(url)
        }
    }

    private func writeData(_ data: Data, to url: URL) throws {
        try prepareStorage()
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: - SQLite Initialization & Legacy v1 One-Way Migration

    private func ensureDatabaseOpen() throws -> OpaquePointer {
        guard readable else { throw error(lastError ?? "剪贴板资料不可写入。") }
        if let db { return db }
        try prepareStorage()
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw error("无法打开剪贴板数据库（\(rc)）。")
        }
        do {
            sqlite3_busy_timeout(handle, 3000)
            guard ClipboardSQLiteBridge.registerLocalizedMatchFunction(handle) else {
                throw error("无法初始化剪贴板搜索函数。")
            }
            try execSQL(handle, "PRAGMA journal_mode = WAL;")
            try execSQL(handle, "PRAGMA synchronous = NORMAL;")
            try execSQL(handle, "PRAGMA fullfsync = 0;")
            try execSQL(handle, "PRAGMA wal_autocheckpoint = 1000;")
            try initializeSchema(handle)
            try seedSettingsRowIfMissing(handle, settings: state.settings)
            self.db = handle
            applySQLiteFilePermissions()
            try ensureTombstoneFile()
            return handle
        } catch {
            sqlite3_close_v2(handle)
            throw error
        }
    }

    private func initializeSchema(_ handle: OpaquePointer) throws {
        try execSQL(handle, """
        CREATE TABLE IF NOT EXISTS meta (
            key TEXT PRIMARY KEY,
            value BLOB NOT NULL
        );
        CREATE TABLE IF NOT EXISTS pinboards (
            sort_order INTEGER NOT NULL,
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            color TEXT,
            item_order_json BLOB
        );
        CREATE TABLE IF NOT EXISTS entries (
            seq INTEGER PRIMARY KEY AUTOINCREMENT,
            sort_seq INTEGER NOT NULL,
            id TEXT UNIQUE NOT NULL,
            content_version INTEGER NOT NULL DEFAULT 1,
            title TEXT NOT NULL,
            text TEXT NOT NULL,
            kind TEXT NOT NULL,
            source_app TEXT NOT NULL,
            source_bundle_id TEXT NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            pinboard_ids_json BLOB NOT NULL,
            ocr_text TEXT NOT NULL,
            fingerprint TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_entries_order ON entries(updated_at DESC, sort_seq DESC);
        """)
    }

    private func ensureTombstoneFile() throws {
        if FileManager.default.fileExists(atPath: legacyIndexURL.path) {
            if let existing = try? Data(contentsOf: legacyIndexURL),
               ClipboardSQLiteBridge.isValidTombstoneData(existing) {
                applyPrivateFilePermissions(legacyIndexURL)
                return
            }
        }
        try writeData(ClipboardSQLiteBridge.makeTombstoneData(), to: legacyIndexURL)
    }

    private func openDatabaseAndLoad() throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw error("无法打开剪贴板数据库（\(rc)）。")
        }
        do {
            sqlite3_busy_timeout(handle, 3000)
            guard ClipboardSQLiteBridge.registerLocalizedMatchFunction(handle) else {
                throw error("无法注册剪贴板检索函数。")
            }
            try execSQL(handle, "PRAGMA journal_mode = WAL;")
            try execSQL(handle, "PRAGMA synchronous = NORMAL;")
            try execSQL(handle, "PRAGMA fullfsync = 0;")
            let loaded = try loadFullState(from: handle)
            self.db = handle
            self.state = loaded.state
            self.entrySeqByID = loaded.seqByID
            self.nextSortSeq = loaded.maxSortSeq + 1
            applySQLiteFilePermissions()
        } catch {
            sqlite3_close_v2(handle)
            throw error
        }
    }

    private func loadFullState(from handle: OpaquePointer) throws -> (state: LegacyClipboardStateV1, seqByID: [String: Int64], maxSortSeq: Int64) {
        var loaded = LegacyClipboardStateV1()

        // 1. Settings from meta
        var metaStmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT value FROM meta WHERE key = 'settings';", -1, &metaStmt, nil) == SQLITE_OK else {
            throw error("剪贴板配置表损坏。")
        }
        defer { sqlite3_finalize(metaStmt) }
        let metaStep = sqlite3_step(metaStmt)
        guard metaStep == SQLITE_ROW else {
            throw error("剪贴板配置缺失或已损坏。")
        }
        let settingsData = ClipboardSQLiteBridge.columnData(metaStmt, 0)
        loaded.settings = try JSONDecoder().decode(ClipboardSettings.self, from: settingsData)
        _ = try validate(loaded.settings)

        // 2. Pinboards
        var pinStmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT id, name, color, item_order_json FROM pinboards ORDER BY sort_order ASC;", -1, &pinStmt, nil) == SQLITE_OK else {
            throw error("剪贴板收藏夹表损坏。")
        }
        defer { sqlite3_finalize(pinStmt) }
        var seenBoards = Set<String>()
        while true {
            let step = sqlite3_step(pinStmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw error("读取收藏夹失败。") }
            let id = ClipboardSQLiteBridge.columnUTF8(pinStmt, 0)
            guard !id.isEmpty, seenBoards.insert(id).inserted else {
                throw error("剪贴板收藏夹包含重复或无效标识。")
            }
            let name = ClipboardSQLiteBridge.columnUTF8(pinStmt, 1)
            let color: String? = sqlite3_column_type(pinStmt, 2) == SQLITE_NULL ? nil : ClipboardSQLiteBridge.columnUTF8(pinStmt, 2)
            var itemOrder: [String]? = nil
            if sqlite3_column_type(pinStmt, 3) != SQLITE_NULL {
                let orderData = ClipboardSQLiteBridge.columnData(pinStmt, 3)
                if !orderData.isEmpty {
                    itemOrder = try JSONDecoder().decode([String].self, from: orderData)
                }
            }
            loaded.pinboards.append(ClipboardPinboard(id: id, name: name, color: color, itemOrder: itemOrder))
        }

        // 3. Entries ordered newest-first
        var entryStmt: OpaquePointer?
        let sql = """
        SELECT id, content_version, title, text, kind, source_app, source_bundle_id,
               created_at, updated_at, pinboard_ids_json, ocr_text, fingerprint, sort_seq
        FROM entries
        ORDER BY updated_at DESC, sort_seq DESC;
        """
        guard sqlite3_prepare_v2(handle, sql, -1, &entryStmt, nil) == SQLITE_OK else {
            throw error("剪贴板条目表损坏。")
        }
        defer { sqlite3_finalize(entryStmt) }
        var seenEntries = Set<String>()
        var seqMap = [String: Int64]()
        var maxSeq: Int64 = 0
        while true {
            let step = sqlite3_step(entryStmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw error("读取剪贴板历史失败。") }
            let id = ClipboardSQLiteBridge.columnUTF8(entryStmt, 0)
            guard UUID(uuidString: id) != nil, seenEntries.insert(id).inserted else {
                throw error("剪贴板索引包含无效或重复的标识。")
            }
            let contentVersion = UInt64(max(1, sqlite3_column_int64(entryStmt, 1)))
            let title = ClipboardSQLiteBridge.columnUTF8(entryStmt, 2)
            let text = ClipboardSQLiteBridge.columnUTF8(entryStmt, 3)
            let kind = ClipboardSQLiteBridge.columnUTF8(entryStmt, 4)
            let sourceApp = ClipboardSQLiteBridge.columnUTF8(entryStmt, 5)
            let sourceBundleID = ClipboardSQLiteBridge.columnUTF8(entryStmt, 6)
            let createdAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(entryStmt, 7))
            let updatedAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(entryStmt, 8))
            let pinData = ClipboardSQLiteBridge.columnData(entryStmt, 9)
            let pinboardIDs = pinData.isEmpty ? [] : (try JSONDecoder().decode([String].self, from: pinData))
            let ocrText = ClipboardSQLiteBridge.columnUTF8(entryStmt, 10)
            let fingerprint = ClipboardSQLiteBridge.columnUTF8(entryStmt, 11)
            let sortSeq = sqlite3_column_int64(entryStmt, 12)
            seqMap[id] = sortSeq
            if sortSeq > maxSeq { maxSeq = sortSeq }
            loaded.entries.append(ClipboardEntry(
                id: id, contentVersion: contentVersion, title: title, text: text, kind: kind,
                sourceApp: sourceApp, sourceBundleID: sourceBundleID,
                createdAt: createdAt, updatedAt: updatedAt,
                pinboardIDs: pinboardIDs, ocrText: ocrText, fingerprint: fingerprint
            ))
        }
        return (loaded, seqMap, maxSeq)
    }

    private func migrateLegacyV1File() throws {
        let raw = try Data(contentsOf: legacyIndexURL)
        if ClipboardSQLiteBridge.isValidTombstoneData(raw) {
            throw error("剪贴板数据库文件缺失。")
        }
        var legacy = try JSONDecoder().decode(LegacyClipboardStateV1.self, from: raw)
        guard legacy.version == 1 else {
            throw error("剪贴板资料版本不兼容，请保留资料并升级「趁手」。")
        }
        guard legacy.entries.allSatisfy({ UUID(uuidString: $0.id) != nil }),
              Set(legacy.entries.map(\.id)).count == legacy.entries.count,
              Set(legacy.pinboards.map(\.id)).count == legacy.pinboards.count else {
            throw error("剪贴板索引包含无效或重复的标识。")
        }
        _ = try validate(legacy.settings)
        legacy.entries.sort { $0.updatedAt > $1.updatedAt }

        let fm = FileManager.default
        try prepareStorage()

        let stagingDBURL = directory.appendingPathComponent("clipboard-migrating-\(UUID().uuidString).sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? fm.removeItem(atPath: stagingDBURL.path + suffix)
            }
        }

        var stagingHandle: OpaquePointer?
        guard sqlite3_open_v2(stagingDBURL.path, &stagingHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let stagingHandle else {
            if let stagingHandle { sqlite3_close_v2(stagingHandle) }
            throw error("无法创建迁移数据库。")
        }

        var closedStaging = false
        defer {
            if !closedStaging { sqlite3_close_v2(stagingHandle) }
        }

        try execSQL(stagingHandle, "PRAGMA journal_mode = DELETE;")
        try execSQL(stagingHandle, "PRAGMA synchronous = FULL;")
        try initializeSchema(stagingHandle)
        try execSQL(stagingHandle, "BEGIN IMMEDIATE TRANSACTION;")

        try upsertSettingsRow(stagingHandle, settings: legacy.settings)
        try replacePinboardsRows(stagingHandle, pinboards: legacy.pinboards)

        var seqMap = [String: Int64]()
        var seqCounter: Int64 = 0
        // Insert oldest-to-newest so sort_seq increases with recency, preserving ties identically.
        for entry in legacy.entries.reversed() {
            seqCounter += 1
            seqMap[entry.id] = seqCounter
            try insertEntryRow(stagingHandle, entry: entry, sortSeq: seqCounter)
        }
        try execSQL(stagingHandle, "COMMIT;")

        // Verify full round-trip integrity BEFORE switching primary storage!
        let verified = try loadFullState(from: stagingHandle)
        guard verified.state.entries.map(\.id) == legacy.entries.map(\.id),
              verified.state.pinboards.map(\.id) == legacy.pinboards.map(\.id),
              verified.state.settings.mcpEnabled == legacy.settings.mcpEnabled,
              verified.state.settings.mcpIncludeHistory == legacy.settings.mcpIncludeHistory,
              verified.state.entries.reduce(0, { $0 + $1.text.utf8.count + $1.ocrText.utf8.count })
                == legacy.entries.reduce(0, { $0 + $1.text.utf8.count + $1.ocrText.utf8.count }) else {
            throw error("剪贴板迁移完整性校验未通过，原文件未修改。")
        }

        sqlite3_close_v2(stagingHandle)
        closedStaging = true

        // Archive original v1 JSON outside the legacy reader path before publishing database + tombstone.
        let backupDir = migrationBackupURL.deletingLastPathComponent()
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backupDir.path)
        try raw.write(to: migrationBackupURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: migrationBackupURL.path)

        if ClipboardSQLiteBridge.isEmptyPlaceholderDatabase(at: databaseURL) {
            try? fm.removeItem(at: databaseURL)
        }
        try fm.moveItem(at: stagingDBURL, to: databaseURL)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path)

        // Atomically tombstone clipboard/state.json so any connected old v0.1.3 MCP helper fails closed immediately.
        try writeData(ClipboardSQLiteBridge.makeTombstoneData(), to: legacyIndexURL)

        try openDatabaseAndLoad()
    }

    // MARK: - SQLite Transaction & Row Helpers

    private func execSQL(_ handle: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let detail = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw error("剪贴板数据库操作失败：\(detail)")
        }
    }

    private func performTransaction(durableSecurityCommit: Bool = false, _ body: (OpaquePointer) throws -> Void) throws {
        let handle = try ensureDatabaseOpen()
        if durableSecurityCommit {
            guard sqlite3_get_autocommit(handle) != 0 else {
                throw error("剪贴板数据库存在未完成事务。")
            }
            try execSQL(handle, "PRAGMA fullfsync = 1;")
            try execSQL(handle, "PRAGMA synchronous = FULL;")
            guard ClipboardSQLiteBridge.readPragmaInt(handle, "synchronous") == 2,
                  ClipboardSQLiteBridge.readPragmaInt(handle, "fullfsync") == 1 else {
                throw error("无法开启剪贴板安全刷盘模式。")
            }
        }
        defer {
            if durableSecurityCommit, sqlite3_get_autocommit(handle) != 0 {
                try? execSQL(handle, "PRAGMA fullfsync = 0;")
                try? execSQL(handle, "PRAGMA synchronous = NORMAL;")
            }
        }

        try execSQL(handle, "BEGIN IMMEDIATE TRANSACTION;")
        do {
            try body(handle)
            try execSQL(handle, "COMMIT;")
            guard sqlite3_get_autocommit(handle) != 0 else {
                throw error("剪贴板事务提交状态异常。")
            }
            if durableSecurityCommit {
                var logFrames: Int32 = 0
                var ckptFrames: Int32 = 0
                _ = sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_PASSIVE, &logFrames, &ckptFrames)
            }
            applySQLiteFilePermissions()
        } catch {
            if sqlite3_get_autocommit(handle) == 0 {
                _ = sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            }
            throw error
        }
    }

    private func seedSettingsRowIfMissing(_ handle: OpaquePointer, settings: ClipboardSettings) throws {
        let encoded = try JSONEncoder().encode(settings)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "INSERT OR IGNORE INTO meta (key, value) VALUES ('settings', ?1);", -1, &stmt, nil) == SQLITE_OK else {
            throw error("无法初始化剪贴板默认配置。")
        }
        defer { sqlite3_finalize(stmt) }
        try ClipboardSQLiteBridge.bindData(stmt, index: 1, encoded)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw error("初始化剪贴板默认配置失败。")
        }
    }

    private func upsertSettingsRow(_ handle: OpaquePointer, settings: ClipboardSettings) throws {
        let encoded = try JSONEncoder().encode(settings)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "INSERT OR REPLACE INTO meta (key, value) VALUES ('settings', ?1);", -1, &stmt, nil) == SQLITE_OK else {
            throw error("无法写入剪贴板配置。")
        }
        defer { sqlite3_finalize(stmt) }
        try ClipboardSQLiteBridge.bindData(stmt, index: 1, encoded)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw error("保存剪贴板配置失败。")
        }
    }

    private func replacePinboardsRows(_ handle: OpaquePointer, pinboards: [ClipboardPinboard]) throws {
        try execSQL(handle, "DELETE FROM pinboards;")
        guard !pinboards.isEmpty else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "INSERT INTO pinboards (sort_order, id, name, color, item_order_json) VALUES (?1, ?2, ?3, ?4, ?5);", -1, &stmt, nil) == SQLITE_OK else {
            throw error("无法写入收藏夹。")
        }
        defer { sqlite3_finalize(stmt) }
        for (idx, board) in pinboards.enumerated() {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_int64(stmt, 1, Int64(idx))
            try ClipboardSQLiteBridge.bindUTF8(stmt, index: 2, board.id)
            try ClipboardSQLiteBridge.bindUTF8(stmt, index: 3, board.name)
            if let color = board.color {
                try ClipboardSQLiteBridge.bindUTF8(stmt, index: 4, color)
            } else {
                sqlite3_bind_null(stmt, 4)
            }
            if let order = board.itemOrder {
                try ClipboardSQLiteBridge.bindData(stmt, index: 5, try JSONEncoder().encode(order))
            } else {
                sqlite3_bind_null(stmt, 5)
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw error("保存收藏夹失败。")
            }
        }
    }

    private func insertEntryRow(_ handle: OpaquePointer, entry: ClipboardEntry, sortSeq: Int64) throws {
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO entries (
            sort_seq, id, content_version, title, text, kind, source_app, source_bundle_id,
            created_at, updated_at, pinboard_ids_json, ocr_text, fingerprint
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13);
        """
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw error("无法写入剪贴板记录。")
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, sortSeq)
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 2, entry.id)
        sqlite3_bind_int64(stmt, 3, Int64(entry.contentVersion))
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 4, entry.title)
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 5, entry.text)
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 6, entry.kind)
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 7, entry.sourceApp)
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 8, entry.sourceBundleID)
        sqlite3_bind_double(stmt, 9, entry.createdAt.timeIntervalSinceReferenceDate)
        sqlite3_bind_double(stmt, 10, entry.updatedAt.timeIntervalSinceReferenceDate)
        try ClipboardSQLiteBridge.bindData(stmt, index: 11, try JSONEncoder().encode(entry.pinboardIDs))
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 12, entry.ocrText)
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 13, entry.fingerprint)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw error("保存剪贴板记录失败。")
        }
    }

    private func updateEntryRow(_ handle: OpaquePointer, entry: ClipboardEntry, sortSeq: Int64) throws {
        var stmt: OpaquePointer?
        let sql = """
        UPDATE entries
        SET sort_seq = ?1, content_version = ?2, title = ?3, text = ?4, kind = ?5,
            source_app = ?6, source_bundle_id = ?7, updated_at = ?8,
            pinboard_ids_json = ?9, ocr_text = ?10, fingerprint = ?11
        WHERE id = ?12;
        """
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw error("无法更新剪贴板记录。")
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, sortSeq)
        sqlite3_bind_int64(stmt, 2, Int64(entry.contentVersion))
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 3, entry.title)
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 4, entry.text)
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 5, entry.kind)
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 6, entry.sourceApp)
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 7, entry.sourceBundleID)
        sqlite3_bind_double(stmt, 8, entry.updatedAt.timeIntervalSinceReferenceDate)
        try ClipboardSQLiteBridge.bindData(stmt, index: 9, try JSONEncoder().encode(entry.pinboardIDs))
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 10, entry.ocrText)
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 11, entry.fingerprint)
        try ClipboardSQLiteBridge.bindUTF8(stmt, index: 12, entry.id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw error("更新剪贴板记录失败。")
        }
    }

    private func deleteEntryRows(_ handle: OpaquePointer, ids: [String]) throws {
        guard !ids.isEmpty else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "DELETE FROM entries WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK else {
            throw error("无法删除剪贴板记录。")
        }
        defer { sqlite3_finalize(stmt) }
        for id in ids {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            try ClipboardSQLiteBridge.bindUTF8(stmt, index: 1, id)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw error("删除剪贴板记录失败。")
            }
        }
    }

    private func notifyMutation() {
        lastError = nil
        onChange?()
    }

    private func savePayload(_ payload: [[ClipboardRepresentation]], id: String) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try writeData(encoder.encode(payload), to: payloadURL(id))
    }

    private func isEntryAccessible(id: String) -> Bool {
        guard let entry = state.entries.first(where: { $0.id == id }) else { return false }
        guard settings.retentionDays > 0, entry.pinboardIDs.isEmpty else { return true }
        let oldest = Date().addingTimeInterval(-Double(settings.retentionDays) * 86400)
        return entry.updatedAt >= oldest
    }

    func accessiblePayloadURL(id: String) -> URL? {
        guard isEntryAccessible(id: id) else { return nil }
        return try? payloadURL(id)
    }

    func loadPayload(id: String) throws -> [[ClipboardRepresentation]] {
        guard isEntryAccessible(id: id) else { throw error("此剪贴板条目已不存在。") }
        return try PropertyListDecoder().decode([[ClipboardRepresentation]].self, from: Data(contentsOf: payloadURL(id)))
    }

    // MARK: - Demand-Driven Monitoring & Scheduled Resume (Zero Idle Polling)

    func startMonitoring() {
        guard !monitoringRequested else { return }
        monitoringRequested = true
        changeCount = monitorPasteboard.changeCount
        let app = NSWorkspace.shared.frontmostApplication
        activeAppName = app?.localizedName ?? "未知应用"
        activeBundleID = app?.bundleIdentifier ?? ""
        expireHistoryIfNeeded()
        refreshMonitoringSchedule()
    }

    func stopMonitoring() {
        monitoringRequested = false
        stopActiveCaptureTimer()
        resumeTimer?.invalidate()
        resumeTimer = nil
    }

    private func stopActiveCaptureTimer() {
        timer?.invalidate()
        timer = nil
        if let observer = activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            activationObserver = nil
        }
    }

    private func refreshMonitoringSchedule() {
        resumeTimer?.invalidate()
        resumeTimer = nil

        guard monitoringRequested else {
            stopActiveCaptureTimer()
            return
        }

        if settings.paused, let until = settings.pausedUntil {
            stopActiveCaptureTimer()
            let remaining = until.timeIntervalSinceNow
            if remaining <= 0 {
                resumeTimedPauseIfNeeded()
                return
            }
            let oneShot = Timer(timeInterval: remaining, repeats: false) { [weak self] _ in
                self?.resumeTimedPauseIfNeeded()
            }
            oneShot.tolerance = min(0.05, max(0.005, remaining * 0.1))
            resumeTimer = oneShot
            RunLoop.main.add(oneShot, forMode: .common)
            return
        }

        guard settings.enabled, !settings.paused else {
            stopActiveCaptureTimer()
            return
        }

        if activationObserver == nil {
            let app = NSWorkspace.shared.frontmostApplication
            activeAppName = app?.localizedName ?? "未知应用"
            activeBundleID = app?.bundleIdentifier ?? ""
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] notification in
                guard let self else { return }
                self.poll()
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                self.activeAppName = app?.localizedName ?? "未知应用"
                self.activeBundleID = app?.bundleIdentifier ?? ""
            }
        }
        if timer == nil {
            changeCount = monitorPasteboard.changeCount
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
            t.tolerance = 0.15
            timer = t
            RunLoop.main.add(t, forMode: .common)
        }
    }

    private func resumeTimedPauseIfNeeded() {
        guard settings.paused, let until = settings.pausedUntil, until <= Date() else {
            refreshMonitoringSchedule()
            return
        }
        var resumed = settings
        resumed.paused = false
        resumed.pausedUntil = nil
        do { try updateSettings(resumed) }
        catch { lastError = error.localizedDescription; onChange?() }
    }

    private func expireHistoryIfNeeded() {
        guard readable, Date().timeIntervalSince(lastExpirationCheck) >= 60 else { return }
        guard !state.entries.isEmpty || db != nil else { return }
        lastExpirationCheck = Date()
        var next = state
        let removed = prune(&next)
        guard !removed.isEmpty else { return }
        do {
            try performTransaction(durableSecurityCommit: true) { handle in
                try self.deleteEntryRows(handle, ids: removed)
            }
            state = next
            for id in removed { entrySeqByID.removeValue(forKey: id) }
            deletePayloads(removed)
            notifyMutation()
        } catch {
            lastError = error.localizedDescription
            onChange?()
        }
    }

    private func poll() {
        if settings.paused, let until = settings.pausedUntil, until <= Date() {
            resumeTimedPauseIfNeeded()
            return
        }
        expireHistoryIfNeeded()
        guard failedCaptureCount != monitorPasteboard.changeCount else { return }
        do { try flushPendingCapture() }
        catch { lastError = error.localizedDescription; onChange?() }
    }

    func flushPendingCapture() throws {
        let board = monitorPasteboard
        guard board.changeCount != changeCount else { return }
        let previousCount = changeCount
        changeCount = board.changeCount
        guard settings.enabled, !settings.paused else { return }
        do {
            _ = try capture(from: board, sourceApp: activeAppName, sourceBundleID: activeBundleID)
            failedCaptureCount = nil
        } catch {
            failedCaptureCount = board.changeCount
            changeCount = previousCount
            throw error
        }
    }

    func ignoreCurrentPasteboardChange() {
        changeCount = monitorPasteboard.changeCount
        failedCaptureCount = nil
    }

    @discardableResult
    private func validate(_ value: ClipboardSettings) throws -> [NSRegularExpression] {
        guard value.retentionDays >= 0, value.retentionDays <= 36500 else {
            throw error("保留天数必须为 0～36500，0 表示永久保留。")
        }
        if let shortcuts = value.shortcuts {
            let allowed: UInt32 = 256 | 512 | 2048 | 4096
            var used = Set<UInt64>()
            for (action, shortcut) in shortcuts {
                guard ["panel", "stack", "next"].contains(action), shortcut.keyCode <= 127,
                      shortcut.modifiers & ~allowed == 0, shortcut.modifiers & (256 | 2048 | 4096) != 0 else {
                    throw error("快捷键必须包含 Command、Control 或 Option，且使用有效按键。")
                }
                let key = UInt64(shortcut.modifiers) << 8 | UInt64(shortcut.keyCode)
                guard used.insert(key).inserted else { throw error("剪贴板快捷键不能重复。") }
            }
        }
        return try Self.compilePatterns(value.ignoredPatterns)
    }

    func updateSettings(_ value: ClipboardSettings) throws {
        let compiled = try validate(value)
        let previousSettings = state.settings
        var next = state
        next.settings = value
        if !next.settings.paused { next.settings.pausedUntil = nil }
        let removed = prune(&next)

        let narrowsPermission = (previousSettings.mcpEnabled && !next.settings.mcpEnabled)
            || (previousSettings.mcpIncludeHistory && !next.settings.mcpIncludeHistory)
            || (previousSettings.enabled && !next.settings.enabled)
            || !removed.isEmpty

        try performTransaction(durableSecurityCommit: narrowsPermission) { handle in
            try self.upsertSettingsRow(handle, settings: next.settings)
            if !removed.isEmpty {
                try self.deleteEntryRows(handle, ids: removed)
            }
        }
        state = next
        compiledIgnoredRegexes = compiled
        for id in removed { entrySeqByID.removeValue(forKey: id) }
        deletePayloads(removed)
        ignoreCurrentPasteboardChange()
        refreshMonitoringSchedule()
        notifyMutation()
    }

    private func shouldIgnore(_ text: String, sourceBundleID: String) -> Bool {
        if settings.ignoredBundleIDs.contains(sourceBundleID) { return true }
        guard !compiledIgnoredRegexes.isEmpty else { return false }
        let range = NSRange(text.startIndex..., in: text)
        return compiledIgnoredRegexes.contains { $0.firstMatch(in: text, range: range) != nil }
    }

    @discardableResult
    func capture(from board: NSPasteboard = .general, sourceApp: String = "", sourceBundleID: String = "") throws -> ClipboardEntry? {
        guard settings.enabled, !settings.paused else { return nil }
        return try collect(from: board, sourceApp: sourceApp, sourceBundleID: sourceBundleID, notifyCapture: true)
    }

    @discardableResult
    func importContent(from board: NSPasteboard, sourceApp: String = "拖入内容", sourceBundleID: String = "dev.rustclick.app") throws -> ClipboardEntry? {
        return try collect(from: board, sourceApp: sourceApp, sourceBundleID: sourceBundleID, notifyCapture: false)
    }

    private func collect(from board: NSPasteboard, sourceApp: String, sourceBundleID: String, notifyCapture: Bool) throws -> ClipboardEntry? {
        guard readable else { throw error(lastError ?? "剪贴板资料不可读取。") }
        let observedCount = board.changeCount
        let blocked = Set([
            "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
            "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword", "com.typeit4me.clipping"
        ])
        let items = board.pasteboardItems ?? []
        guard !items.isEmpty,
              !items.contains(where: { item in item.types.contains { blocked.contains($0.rawValue) } }),
              !settings.ignoredBundleIDs.contains(sourceBundleID) else { return nil }
        let supported: Set<String> = Set([
            NSPasteboard.PasteboardType.string, .rtf, .rtfd, .html, .png, .tiff, .fileURL, .URL, .pdf
        ].map(\.rawValue))
        var size = 0
        var payload = [[ClipboardRepresentation]]()
        for item in items {
            var representations = [ClipboardRepresentation]()
            for type in item.types where supported.contains(type.rawValue) {
                guard var data = item.data(forType: type), !data.isEmpty else { continue }
                if type == .fileURL,
                   let raw = String(data: data, encoding: .utf8),
                   let parsed = URL(string: raw),
                   let resolved = (parsed as NSURL).filePathURL {
                    data = Data(resolved.absoluteString.utf8)
                }
                size += data.count
                guard size <= Self.maximumCaptureBytes else { throw error("此条剪贴板内容超过 32 MB，已跳过记录。") }
                representations.append(ClipboardRepresentation(type: type.rawValue, data: data))
            }
            if !representations.isEmpty { payload.append(representations) }
        }
        // Guard against pasteboard tearing if another copy landed mid-read.
        if board.changeCount != observedCount {
            throw error("剪贴板内容在读取期间发生变化，将在下次检查时重新获取。")
        }
        guard !payload.isEmpty else { return nil }
        let text = plainText(payload)
        guard !shouldIgnore(text, sourceBundleID: sourceBundleID) else { return nil }
        let fingerprint = digest(payload)
        let now = Date()

        var next = state
        let entry: ClipboardEntry
        let isExisting: Bool
        let sortSeq = nextSortSeq
        var wroteNewPayloadID: String?

        if let position = next.entries.firstIndex(where: { $0.fingerprint == fingerprint }) {
            var previous = next.entries.remove(at: position)
            previous.updatedAt = now
            previous.sourceApp = sourceApp
            previous.sourceBundleID = sourceBundleID
            entry = previous
            isExisting = true
        } else {
            let kind = contentKind(payload, text: text)
            let newID = UUID().uuidString
            entry = ClipboardEntry(
                id: newID, contentVersion: 1, title: titleFor(text: text, kind: kind), text: text,
                kind: kind, sourceApp: sourceApp, sourceBundleID: sourceBundleID,
                createdAt: now, updatedAt: now, pinboardIDs: [], ocrText: "", fingerprint: fingerprint
            )
            // Persist external binary payload BEFORE committing the SQLite row.
            try savePayload(payload, id: newID)
            wroteNewPayloadID = newID
            isExisting = false
        }

        next.entries.insert(entry, at: 0)
        let removed = prune(&next)

        do {
            try performTransaction { handle in
                if isExisting {
                    try self.updateEntryRow(handle, entry: entry, sortSeq: sortSeq)
                } else {
                    try self.insertEntryRow(handle, entry: entry, sortSeq: sortSeq)
                }
                if !removed.isEmpty {
                    try self.deleteEntryRows(handle, ids: removed)
                }
            }
        } catch {
            if let newID = wroteNewPayloadID { deletePayloads([newID]) }
            throw error
        }

        nextSortSeq += 1
        entrySeqByID[entry.id] = sortSeq
        for id in removed { entrySeqByID.removeValue(forKey: id) }
        state = next
        deletePayloads(removed)
        notifyMutation()

        if entry.kind == "image", entry.ocrText.isEmpty {
            recognizeText(entry: entry, payload: payload)
        }
        if notifyCapture {
            onCaptureWithChangeCount?(entry, observedCount)
            onCapture?(entry)
        }
        return entry
    }

    private func digest(_ payload: [[ClipboardRepresentation]]) -> String {
        var hash = SHA256()
        for item in payload {
            hash.update(data: Data("item\n".utf8))
            for representation in item.sorted(by: { $0.type < $1.type }) {
                hash.update(data: Data("\(representation.type):\(representation.data.count)\n".utf8))
                hash.update(data: representation.data)
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func plainText(_ payload: [[ClipboardRepresentation]]) -> String {
        payload.compactMap { representations -> String? in
            if let value = representations.first(where: { $0.type == NSPasteboard.PasteboardType.fileURL.rawValue }),
               let string = String(data: value.data, encoding: .utf8), let url = URL(string: string) { return url.path }
            for type in [NSPasteboard.PasteboardType.string, .URL] {
                if let value = representations.first(where: { $0.type == type.rawValue }),
                   let string = String(data: value.data, encoding: .utf8) { return string }
            }
            if let value = representations.first(where: { $0.type == NSPasteboard.PasteboardType.rtfd.rawValue }),
               let attributed = NSAttributedString(rtfd: value.data, documentAttributes: nil) { return attributed.string }
            if let value = representations.first(where: { $0.type == NSPasteboard.PasteboardType.rtf.rawValue }),
               let attributed = NSAttributedString(rtf: value.data, documentAttributes: nil) { return attributed.string }
            if let value = representations.first(where: { $0.type == NSPasteboard.PasteboardType.html.rawValue }),
               let html = String(data: value.data, encoding: .utf8) {
                return html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                    .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
                    .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return nil
        }.joined(separator: "\n")
    }

    private func contentKind(_ payload: [[ClipboardRepresentation]], text: String) -> String {
        let types = Set(payload.flatMap { $0.map(\.type) })
        if types.contains(NSPasteboard.PasteboardType.fileURL.rawValue) { return "files" }
        if types.contains(NSPasteboard.PasteboardType.png.rawValue)
            || types.contains(NSPasteboard.PasteboardType.tiff.rawValue)
            || types.contains(NSPasteboard.PasteboardType.pdf.rawValue) { return "image" }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(of: "^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$", options: .regularExpression) != nil { return "color" }
        if let url = URL(string: trimmed), ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? ""), !trimmed.contains("\n") { return "link" }
        return "text"
    }

    private func titleFor(text: String, kind: String) -> String {
        let first = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        if !first.isEmpty { return String(first.prefix(100)) }
        return kind == "image" ? "图片" : kind == "files" ? "文件" : "剪贴板内容"
    }

    // MARK: - Search (Empty-Query Fast Path + Exact Foundation Substring Semantics + Cancellable Async SQLite Reader)

    private static func entryMatchesTerms(_ entry: ClipboardEntry, terms: [String]) -> Bool {
        guard !terms.isEmpty else { return true }
        return terms.allSatisfy { term in
            (!entry.title.isEmpty && entry.title.localizedCaseInsensitiveContains(term))
                || (!entry.sourceApp.isEmpty && entry.sourceApp.localizedCaseInsensitiveContains(term))
                || (!entry.sourceBundleID.isEmpty && entry.sourceBundleID.localizedCaseInsensitiveContains(term))
                || (!entry.text.isEmpty && entry.text.localizedCaseInsensitiveContains(term))
                || (!entry.ocrText.isEmpty && entry.ocrText.localizedCaseInsensitiveContains(term))
        }
    }

    func query(text: String = "", kind: String? = nil, sourceBundleID: String? = nil,
               since: Date? = nil, pinboardID: String? = nil, limit: Int? = nil) -> [ClipboardEntry] {
        let terms = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let customPinOrder = pinboardID.flatMap { id in pinboards.first(where: { $0.id == id })?.itemOrder }

        var matches = [ClipboardEntry]()
        if let limit, limit > 0, customPinOrder == nil {
            matches.reserveCapacity(min(limit, state.entries.count))
        }
        let retentionDays = settings.retentionDays
        let oldest = retentionDays > 0 ? Date().addingTimeInterval(-Double(retentionDays) * 86400) : .distantPast

        for entry in state.entries {
            if retentionDays > 0, entry.pinboardIDs.isEmpty, entry.updatedAt < oldest { continue }
            if let kind, !kind.isEmpty, entry.kind != kind { continue }
            if let sourceBundleID, !sourceBundleID.isEmpty, entry.sourceBundleID != sourceBundleID { continue }
            if let since, entry.updatedAt < since { continue }
            if let pinboardID, !pinboardID.isEmpty, !entry.pinboardIDs.contains(pinboardID) { continue }
            // Empty-query fast path completely skips string concatenation and ICU matching!
            if !terms.isEmpty && !Self.entryMatchesTerms(entry, terms: terms) { continue }
            matches.append(entry)
            if let limit, limit > 0, customPinOrder == nil, matches.count >= limit {
                break
            }
        }

        if let order = customPinOrder {
            var rank = [String: Int]()
            for (index, id) in order.enumerated() where rank[id] == nil { rank[id] = index }
            let seqMap = entrySeqByID
            matches.sort {
                let left = rank[$0.id] ?? Int.max, right = rank[$1.id] ?? Int.max
                if left != right { return left < right }
                if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                return (seqMap[$0.id] ?? 0) > (seqMap[$1.id] ?? 0)
            }
            if let limit, limit > 0, matches.count > limit {
                return Array(matches.prefix(limit))
            }
        }
        return matches
    }

    func cancelAsyncSearches() {
        searchLock.lock()
        searchGeneration &+= 1
        if let sdb = searchDB {
            sqlite3_interrupt(sdb)
        }
        searchLock.unlock()
    }

    /// Background cancellable search over an independent read-only SQLite connection.
    /// Starting a newer search interrupts any in-flight SQLite scan (`sqlite3_interrupt`),
    /// and stale completions are dropped via `searchGeneration`.
    @discardableResult
    func searchAsync(text: String = "", kind: String? = nil, sourceBundleID: String? = nil,
                     since: Date? = nil, pinboardID: String? = nil, limit: Int? = nil,
                     completion: @escaping ([ClipboardEntry]) -> Void) -> UInt64 {
        searchLock.lock()
        searchGeneration &+= 1
        let generation = searchGeneration
        if let sdb = searchDB {
            sqlite3_interrupt(sdb)
        }
        searchLock.unlock()

        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            let syncResult = query(text: text, kind: kind, sourceBundleID: sourceBundleID, since: since, pinboardID: pinboardID, limit: limit)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.searchLock.lock()
                let isCurrent = self.searchGeneration == generation
                self.searchLock.unlock()
                if isCurrent { completion(syncResult) }
            }
            return generation
        }

        let dbPath = databaseURL.path
        let retentionDays = settings.retentionDays
        let customOrder = pinboardID.flatMap { id in pinboards.first(where: { $0.id == id })?.itemOrder }

        searchQueue.async { [weak self] in
            guard let self else { return }
            self.searchLock.lock()
            if self.searchGeneration != generation {
                self.searchLock.unlock()
                return
            }
            if self.searchDB == nil {
                var handle: OpaquePointer?
                if sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
                   let handle {
                    sqlite3_busy_timeout(handle, 2000)
                    ClipboardSQLiteBridge.registerLocalizedMatchFunction(handle)
                    self.searchDB = handle
                }
            }
            let rdb = self.searchDB
            self.searchLock.unlock()

            guard let rdb else { return }
            guard sqlite3_exec(rdb, "BEGIN DEFERRED TRANSACTION;", nil, nil, nil) == SQLITE_OK else { return }
            defer { _ = sqlite3_exec(rdb, "END TRANSACTION;", nil, nil, nil) }

            let terms = text.split(whereSeparator: \.isWhitespace).map(String.init)
            var clauses = ["1=1"]
            var bindOps = [(OpaquePointer) throws -> Void]()
            var nextParam: Int32 = 1

            if retentionDays > 0 {
                let oldest = Date().addingTimeInterval(-Double(retentionDays) * 86400).timeIntervalSinceReferenceDate
                let p = nextParam; nextParam += 1
                clauses.append("(pinboard_ids_json != X'5b5d' OR updated_at >= ?\(p))")
                bindOps.append { sqlite3_bind_double($0, p, oldest) }
            }
            if let kind, !kind.isEmpty {
                let p = nextParam; nextParam += 1
                clauses.append("kind = ?\(p)")
                bindOps.append { try ClipboardSQLiteBridge.bindUTF8($0, index: p, kind) }
            }
            if let sourceBundleID, !sourceBundleID.isEmpty {
                let p = nextParam; nextParam += 1
                clauses.append("source_bundle_id = ?\(p)")
                bindOps.append { try ClipboardSQLiteBridge.bindUTF8($0, index: p, sourceBundleID) }
            }
            if let since {
                let p = nextParam; nextParam += 1
                clauses.append("updated_at >= ?\(p)")
                bindOps.append { sqlite3_bind_double($0, p, since.timeIntervalSinceReferenceDate) }
            }
            for term in terms {
                let p = nextParam; nextParam += 1
                clauses.append("rc_loc_match(title, text, ocr_text, source_app, source_bundle_id, ?\(p)) = 1")
                bindOps.append { try ClipboardSQLiteBridge.bindUTF8($0, index: p, term) }
            }

            let sqlLimit = (limit != nil && customOrder == nil && (pinboardID == nil || pinboardID!.isEmpty))
                ? " LIMIT \(max(1, limit!))" : ""
            let sql = """
            SELECT id, content_version, title, text, kind, source_app, source_bundle_id,
                   created_at, updated_at, pinboard_ids_json, ocr_text, fingerprint, sort_seq
            FROM entries
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY updated_at DESC, sort_seq DESC\(sqlLimit);
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(rdb, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            do { for op in bindOps { try op(stmt) } } catch { return }

            var fetched = [(ClipboardEntry, Int64)]()
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_INTERRUPT { return }
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { return }
                let pinData = ClipboardSQLiteBridge.columnData(stmt, 9)
                let pinIDs = (try? JSONDecoder().decode([String].self, from: pinData)) ?? []
                if let pinboardID, !pinboardID.isEmpty, !pinIDs.contains(pinboardID) { continue }
                let entry = ClipboardEntry(
                    id: ClipboardSQLiteBridge.columnUTF8(stmt, 0),
                    contentVersion: UInt64(max(1, sqlite3_column_int64(stmt, 1))),
                    title: ClipboardSQLiteBridge.columnUTF8(stmt, 2),
                    text: ClipboardSQLiteBridge.columnUTF8(stmt, 3),
                    kind: ClipboardSQLiteBridge.columnUTF8(stmt, 4),
                    sourceApp: ClipboardSQLiteBridge.columnUTF8(stmt, 5),
                    sourceBundleID: ClipboardSQLiteBridge.columnUTF8(stmt, 6),
                    createdAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 7)),
                    updatedAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 8)),
                    pinboardIDs: pinIDs,
                    ocrText: ClipboardSQLiteBridge.columnUTF8(stmt, 10),
                    fingerprint: ClipboardSQLiteBridge.columnUTF8(stmt, 11)
                )
                let sortSeq = sqlite3_column_int64(stmt, 12)
                fetched.append((entry, sortSeq))
                if let limit, limit > 0, customOrder == nil, fetched.count >= limit { break }
            }

            if let order = customOrder {
                var rank = [String: Int]()
                for (index, id) in order.enumerated() where rank[id] == nil { rank[id] = index }
                fetched.sort {
                    let left = rank[$0.0.id] ?? Int.max, right = rank[$1.0.id] ?? Int.max
                    if left != right { return left < right }
                    if $0.0.updatedAt != $1.0.updatedAt { return $0.0.updatedAt > $1.0.updatedAt }
                    return $0.1 > $1.1
                }
            }
            var result = fetched.map(\.0)
            if let limit, limit > 0, result.count > limit {
                result = Array(result.prefix(limit))
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.searchLock.lock()
                let isCurrent = self.searchGeneration == generation
                self.searchLock.unlock()
                if isCurrent { completion(result) }
            }
        }
        return generation
    }

    // MARK: - Pasteboard Write & Mutations

    func write(id: String, to board: NSPasteboard = .general, plainText: Bool = false) throws {
        try write(ids: [id], to: board, plainText: plainText)
    }

    func write(ids: [String], to board: NSPasteboard = .general, plainText: Bool = false) throws {
        guard !ids.isEmpty else { throw error("请先选择剪贴板条目。") }
        let selected = try ids.map { id -> ClipboardEntry in
            guard let entry = entries.first(where: { $0.id == id }) else { throw error("此剪贴板条目已不存在。") }
            return entry
        }
        if !plainText {
            for entry in selected where entry.kind == "files" {
                for url in fileURLs(id: entry.id) where !FileManager.default.fileExists(atPath: url.path) {
                    throw error("原文件已不存在：\(url.lastPathComponent)。文件历史保存的是位置，请先恢复原文件。")
                }
            }
        }
        var objects = [NSPasteboardItem]()
        if plainText {
            let text = selected.map { $0.text.isEmpty ? $0.ocrText : $0.text }.joined(separator: "\n")
            guard !text.isEmpty else { throw error("所选条目没有可粘贴的文字。") }
            let item = NSPasteboardItem(); item.setString(text, forType: .string); objects = [item]
        } else {
            if selected.count > 1, selected.allSatisfy({ ["text", "link", "color"].contains($0.kind) }) {
                let joined = NSMutableAttributedString(string: "")
                for (index, entry) in selected.enumerated() {
                    if index > 0 { joined.append(NSAttributedString(string: "\n")) }
                    joined.append(try attributedText(id: entry.id))
                }
                let item = NSPasteboardItem()
                for representation in try richPayload(joined)[0] {
                    item.setData(representation.data, forType: NSPasteboard.PasteboardType(representation.type))
                }
                objects = [item]
            } else {
                for id in ids {
                    for representations in try loadPayload(id: id) {
                        let item = NSPasteboardItem()
                        for representation in representations {
                            item.setData(representation.data, forType: NSPasteboard.PasteboardType(representation.type))
                        }
                        objects.append(item)
                    }
                }
            }
        }
        board.clearContents()
        guard board.writeObjects(objects) else { throw error("系统剪贴板写入失败。") }
        if board.name == monitorPasteboard.name { ignoreCurrentPasteboardChange() }
    }

    func attributedText(id: String) throws -> NSAttributedString {
        guard let entry = entries.first(where: { $0.id == id }) else { throw error("此剪贴板条目已不存在。") }
        let representations = try loadPayload(id: id).flatMap { $0 }
        if let value = representations.first(where: { $0.type == NSPasteboard.PasteboardType.rtfd.rawValue }),
           let text = NSAttributedString(rtfd: value.data, documentAttributes: nil) { return text }
        if let value = representations.first(where: { $0.type == NSPasteboard.PasteboardType.rtf.rawValue }),
           let text = NSAttributedString(rtf: value.data, documentAttributes: nil) { return text }
        return NSAttributedString(string: entry.text)
    }

    private func richPayload(_ text: NSAttributedString) throws -> [[ClipboardRepresentation]] {
        let range = NSRange(location: 0, length: text.length)
        var result = [ClipboardRepresentation(type: NSPasteboard.PasteboardType.string.rawValue, data: Data(text.string.utf8))]
        var attachments = false
        text.enumerateAttribute(.attachment, in: range) { value, _, _ in if value != nil { attachments = true } }
        let type: NSAttributedString.DocumentType = attachments ? .rtfd : .rtf
        let data = try text.data(from: range, documentAttributes: [.documentType: type])
        result.append(ClipboardRepresentation(type: attachments ? NSPasteboard.PasteboardType.rtfd.rawValue : NSPasteboard.PasteboardType.rtf.rawValue, data: data))
        guard result.reduce(0, { $0 + $1.data.count }) <= Self.maximumCaptureBytes else { throw error("富文本内容超过 32 MB。") }
        return [result]
    }

    @discardableResult
    func editRichText(id: String? = nil, attributedText: NSAttributedString, title: String, pinboardID: String? = nil) throws -> ClipboardEntry {
        guard attributedText.length > 0 else { throw error("请输入文字。") }
        if let pinboardID, !pinboards.contains(where: { $0.id == pinboardID }) { throw error("收藏夹不存在。") }
        let payload = try richPayload(attributedText)
        var next = state
        let entry: ClipboardEntry
        if let id {
            guard let index = next.entries.firstIndex(where: { $0.id == id }),
                  ["text", "link", "color"].contains(next.entries[index].kind) else {
                throw error("只支持编辑文字、链接或颜色条目。")
            }
            let previous = try loadPayload(id: id)
            next.entries[index].contentVersion &+= 1
            next.entries[index].text = attributedText.string
            next.entries[index].title = title.isEmpty ? titleFor(text: attributedText.string, kind: "text") : title
            next.entries[index].kind = contentKind(payload, text: attributedText.string)
            next.entries[index].fingerprint = digest(payload)
            next.entries[index].ocrText = ""
            entry = next.entries[index]
            let seq = entrySeqByID[id] ?? 0
            try savePayload(payload, id: id)
            do {
                try performTransaction { handle in
                    try self.updateEntryRow(handle, entry: entry, sortSeq: seq)
                }
            } catch {
                try? savePayload(previous, id: id)
                throw error
            }
            pendingOCR.removeValue(forKey: id)
        } else {
            let now = Date()
            let sortSeq = nextSortSeq
            entry = ClipboardEntry(
                id: UUID().uuidString, contentVersion: 1,
                title: title.isEmpty ? titleFor(text: attributedText.string, kind: "text") : title,
                text: attributedText.string, kind: contentKind(payload, text: attributedText.string),
                sourceApp: "趁手", sourceBundleID: "dev.rustclick.app",
                createdAt: now, updatedAt: now, pinboardIDs: pinboardID.map { [$0] } ?? [],
                ocrText: "", fingerprint: digest(payload)
            )
            try savePayload(payload, id: entry.id)
            next.entries.insert(entry, at: 0)
            appendPinOrder(entry, to: &next)
            do {
                try performTransaction { handle in
                    try self.insertEntryRow(handle, entry: entry, sortSeq: sortSeq)
                    try self.replacePinboardsRows(handle, pinboards: next.pinboards)
                }
            } catch {
                deletePayloads([entry.id])
                throw error
            }
            nextSortSeq += 1
            entrySeqByID[entry.id] = sortSeq
        }
        state = next
        notifyMutation()
        return entry
    }

    func rotateImage(id: String, clockwise: Bool = true) throws {
        guard let index = state.entries.firstIndex(where: { $0.id == id }), state.entries[index].kind == "image" else {
            throw error("请选择位图条目。")
        }
        let representations = try loadPayload(id: id).flatMap { $0 }
        guard let bitmap = representations.first(where: { [NSPasteboard.PasteboardType.png.rawValue, NSPasteboard.PasteboardType.tiff.rawValue].contains($0.type) }),
              let original = NSBitmapImageRep(data: bitmap.data)?.cgImage else {
            throw error("仅支持 PNG/TIFF 位图旋转；PDF 不会被转换或覆盖。")
        }
        guard let context = CGContext(
            data: nil, width: original.height, height: original.width, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw error("图片无法旋转。") }
        if clockwise { context.translateBy(x: 0, y: CGFloat(original.width)); context.rotate(by: -.pi / 2) }
        else { context.translateBy(x: CGFloat(original.height), y: 0); context.rotate(by: .pi / 2) }
        context.draw(original, in: CGRect(x: 0, y: 0, width: original.width, height: original.height))
        guard let rotated = context.makeImage(),
              let png = NSBitmapImageRep(cgImage: rotated).representation(using: .png, properties: [:]),
              png.count <= Self.maximumCaptureBytes else {
            throw error("旋转后的图片无法保存或超过 32 MB。")
        }
        let payload = [[ClipboardRepresentation(type: NSPasteboard.PasteboardType.png.rawValue, data: png)]]
        let previous = try loadPayload(id: id)
        var next = state
        next.entries[index].contentVersion &+= 1
        next.entries[index].fingerprint = digest(payload)
        next.entries[index].ocrText = ""
        let updatedEntry = next.entries[index]
        let seq = entrySeqByID[id] ?? 0
        try savePayload(payload, id: id)
        do {
            try performTransaction { handle in
                try self.updateEntryRow(handle, entry: updatedEntry, sortSeq: seq)
            }
        } catch {
            try? savePayload(previous, id: id)
            throw error
        }
        state = next
        notifyMutation()
        recognizeText(entry: updatedEntry, payload: payload)
    }

    func image(id: String) -> NSImage? {
        guard let payload = try? loadPayload(id: id) else { return nil }
        for representation in payload.flatMap({ $0 }) where [
            NSPasteboard.PasteboardType.png.rawValue,
            NSPasteboard.PasteboardType.tiff.rawValue,
            NSPasteboard.PasteboardType.pdf.rawValue
        ].contains(representation.type) {
            if let image = NSImage(data: representation.data) { return image }
        }
        return nil
    }

    static func decodeThumbnail(fromPayloadURL url: URL, maxPixelSize: Int = 960) -> (image: NSImage, width: Int, height: Int, cost: Int)? {
        guard let payload = try? PropertyListDecoder().decode([[ClipboardRepresentation]].self, from: Data(contentsOf: url)) else {
            return nil
        }
        let imageTypes: Set<String> = [
            NSPasteboard.PasteboardType.png.rawValue,
            NSPasteboard.PasteboardType.tiff.rawValue,
            NSPasteboard.PasteboardType.pdf.rawValue
        ]
        for representation in payload.flatMap({ $0 }) where imageTypes.contains(representation.type) {
            if representation.type != NSPasteboard.PasteboardType.pdf.rawValue,
               let source = CGImageSourceCreateWithData(representation.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
               let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let rawWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
               let rawHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
               rawWidth > 0, rawHeight > 0 {
                let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
                let swapped = (5...8).contains(orientation)
                let pixelWidth = swapped ? rawHeight : rawWidth
                let pixelHeight = swapped ? rawWidth : rawHeight
                let dpiX = (properties[swapped ? kCGImagePropertyDPIHeight : kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue ?? 72
                let dpiY = (properties[swapped ? kCGImagePropertyDPIWidth : kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue ?? 72
                let pointWidth = dpiX > 0 ? pixelWidth * 72.0 / dpiX : pixelWidth
                let pointHeight = dpiY > 0 ? pixelHeight * 72.0 / dpiY : pixelHeight
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize)
                ]
                if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    let size = NSSize(width: max(1, pointWidth), height: max(1, pointHeight))
                    let thumb = NSImage(cgImage: cgImage, size: size)
                    let cost = max(1, cgImage.bytesPerRow * cgImage.height)
                    return (thumb, Int(size.width), Int(size.height), cost)
                }
            }
            if let fallback = NSImage(data: representation.data), fallback.size.width > 0, fallback.size.height > 0 {
                let targetHeight = min(fallback.size.height, CGFloat(maxPixelSize) / 2)
                let scale = targetHeight / fallback.size.height
                let renderSize = NSSize(width: max(1, round(fallback.size.width * scale)),
                                        height: max(1, round(fallback.size.height * scale)))
                let rendered = NSImage(size: fallback.size)
                if let rep = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: max(1, Int(renderSize.width * 2)),
                    pixelsHigh: max(1, Int(renderSize.height * 2)), bitsPerSample: 8, samplesPerPixel: 4,
                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
                ) {
                    rep.size = fallback.size
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                    fallback.draw(in: NSRect(origin: .zero, size: fallback.size))
                    NSGraphicsContext.restoreGraphicsState()
                    rendered.addRepresentation(rep)
                    let cost = max(1, rep.bytesPerRow * rep.pixelsHigh)
                    return (rendered, Int(fallback.size.width), Int(fallback.size.height), cost)
                }
                return (fallback, Int(fallback.size.width), Int(fallback.size.height), representation.data.count)
            }
        }
        return nil
    }

    func fileURLs(id: String) -> [URL] {
        guard let payload = try? loadPayload(id: id) else { return [] }
        return payload.flatMap { $0 }.filter { $0.type == NSPasteboard.PasteboardType.fileURL.rawValue }.compactMap {
            guard let string = String(data: $0.data, encoding: .utf8), let url = URL(string: string), url.isFileURL else { return nil }
            return url
        }
    }

    @discardableResult
    func addText(_ text: String, title: String = "", pinboardID: String? = nil) throws -> ClipboardEntry {
        guard !text.isEmpty else { throw error("请输入文字。") }
        guard text.utf8.count <= Self.maximumCaptureBytes else { throw error("文字超过 32 MB。") }
        if let id = pinboardID, !pinboards.contains(where: { $0.id == id }) { throw error("收藏夹不存在。") }
        let payload = [[ClipboardRepresentation(type: NSPasteboard.PasteboardType.string.rawValue, data: Data(text.utf8))]]
        let now = Date()
        let sortSeq = nextSortSeq
        let entry = ClipboardEntry(
            id: UUID().uuidString, contentVersion: 1,
            title: title.isEmpty ? titleFor(text: text, kind: "text") : title,
            text: text, kind: contentKind(payload, text: text),
            sourceApp: "趁手", sourceBundleID: "dev.rustclick.app",
            createdAt: now, updatedAt: now, pinboardIDs: pinboardID.map { [$0] } ?? [],
            ocrText: "", fingerprint: digest(payload)
        )
        try savePayload(payload, id: entry.id)
        var next = state
        next.entries.insert(entry, at: 0)
        appendPinOrder(entry, to: &next)
        do {
            try performTransaction { handle in
                try self.insertEntryRow(handle, entry: entry, sortSeq: sortSeq)
                if !entry.pinboardIDs.isEmpty {
                    try self.replacePinboardsRows(handle, pinboards: next.pinboards)
                }
            }
        } catch {
            deletePayloads([entry.id])
            throw error
        }
        nextSortSeq += 1
        entrySeqByID[entry.id] = sortSeq
        state = next
        notifyMutation()
        return entry
    }

    func edit(id: String, text: String, title: String) throws {
        guard let index = state.entries.firstIndex(where: { $0.id == id }),
              ["text", "link", "color"].contains(state.entries[index].kind) else {
            throw error("只支持编辑文字、链接或颜色条目。")
        }
        guard !text.isEmpty, text.utf8.count <= Self.maximumCaptureBytes else { throw error("文字不能为空或超过 32 MB。") }
        let payload = [[ClipboardRepresentation(type: NSPasteboard.PasteboardType.string.rawValue, data: Data(text.utf8))]]
        let oldPayload = try loadPayload(id: id)
        var next = state
        next.entries[index].contentVersion &+= 1
        next.entries[index].text = text
        next.entries[index].title = title.isEmpty ? titleFor(text: text, kind: "text") : title
        next.entries[index].kind = contentKind(payload, text: text)
        next.entries[index].fingerprint = digest(payload)
        next.entries[index].ocrText = ""
        let updated = next.entries[index]
        let seq = entrySeqByID[id] ?? 0
        try savePayload(payload, id: id)
        do {
            try performTransaction { handle in
                try self.updateEntryRow(handle, entry: updated, sortSeq: seq)
            }
        } catch {
            try? savePayload(oldPayload, id: id)
            throw error
        }
        pendingOCR.removeValue(forKey: id)
        state = next
        notifyMutation()
    }

    func rename(id: String, title: String) throws {
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, let index = state.entries.firstIndex(where: { $0.id == id }) else {
            throw error("条目不存在或标题为空。")
        }
        var next = state
        next.entries[index].title = cleaned
        let updated = next.entries[index]
        let seq = entrySeqByID[id] ?? 0
        try performTransaction { handle in
            try self.updateEntryRow(handle, entry: updated, sortSeq: seq)
        }
        state = next
        notifyMutation()
    }

    @discardableResult
    func addPinboard(name: String) throws -> ClipboardPinboard {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw error("请输入收藏夹名称。") }
        let board = ClipboardPinboard(id: UUID().uuidString, name: cleaned)
        var next = state
        next.pinboards.append(board)
        try performTransaction { handle in
            try self.replacePinboardsRows(handle, pinboards: next.pinboards)
        }
        state = next
        notifyMutation()
        return board
    }

    func renamePinboard(id: String, name: String) throws {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, let index = pinboards.firstIndex(where: { $0.id == id }) else {
            throw error("收藏夹不存在或名称为空。")
        }
        var next = state
        next.pinboards[index].name = cleaned
        try performTransaction { handle in
            try self.replacePinboardsRows(handle, pinboards: next.pinboards)
        }
        state = next
        notifyMutation()
    }

    func setPinboardColor(id: String, color: String) throws {
        let cleaned = color.hasPrefix("#") ? String(color.dropFirst()) : color
        guard cleaned.range(of: "^[0-9a-fA-F]{6}$", options: .regularExpression) != nil else {
            throw error("收藏夹颜色必须为六位十六进制色值，例如 5B8DEF。")
        }
        guard let index = pinboards.firstIndex(where: { $0.id == id }) else { throw error("收藏夹不存在。") }
        var next = state
        next.pinboards[index].color = cleaned.uppercased()
        try performTransaction { handle in
            try self.replacePinboardsRows(handle, pinboards: next.pinboards)
        }
        state = next
        notifyMutation()
    }

    func movePinboard(id: String, offset: Int) throws {
        guard let index = pinboards.firstIndex(where: { $0.id == id }) else { throw error("收藏夹不存在。") }
        let destination = index + max(-index, min(offset, pinboards.count - 1 - index))
        guard destination != index else { return }
        var next = state
        let board = next.pinboards.remove(at: index)
        next.pinboards.insert(board, at: destination)
        try performTransaction { handle in
            try self.replacePinboardsRows(handle, pinboards: next.pinboards)
        }
        state = next
        notifyMutation()
    }

    func movePinnedItem(id: String, pinboardID: String, offset: Int) throws {
        guard let boardIndex = pinboards.firstIndex(where: { $0.id == pinboardID }) else { throw error("收藏夹不存在。") }
        var order = query(pinboardID: pinboardID).map(\.id)
        guard let index = order.firstIndex(of: id) else { throw error("该条目不在所选收藏夹中。") }
        let destination = index + max(-index, min(offset, order.count - 1 - index))
        guard destination != index else { return }
        order.insert(order.remove(at: index), at: destination)
        var next = state
        next.pinboards[boardIndex].itemOrder = order
        try performTransaction { handle in
            try self.replacePinboardsRows(handle, pinboards: next.pinboards)
        }
        state = next
        notifyMutation()
    }

    private func appendPinOrder(_ entry: ClipboardEntry, to value: inout LegacyClipboardStateV1) {
        for boardIndex in value.pinboards.indices where entry.pinboardIDs.contains(value.pinboards[boardIndex].id) {
            let boardID = value.pinboards[boardIndex].id
            var order = value.pinboards[boardIndex].itemOrder
                ?? value.entries.filter { $0.id != entry.id && $0.pinboardIDs.contains(boardID) }.map(\.id)
            if !order.contains(entry.id) { order.append(entry.id) }
            value.pinboards[boardIndex].itemOrder = order
        }
    }

    func removePinboard(id: String) throws {
        guard pinboards.contains(where: { $0.id == id }) else { throw error("收藏夹不存在。") }
        var next = state
        next.pinboards.removeAll { $0.id == id }
        var modifiedEntries = [ClipboardEntry]()
        for index in next.entries.indices where next.entries[index].pinboardIDs.contains(id) {
            next.entries[index].pinboardIDs.removeAll { $0 == id }
            modifiedEntries.append(next.entries[index])
        }
        let removed = prune(&next)
        let removedSet = Set(removed)
        try performTransaction(durableSecurityCommit: !removed.isEmpty) { handle in
            try self.replacePinboardsRows(handle, pinboards: next.pinboards)
            for entry in modifiedEntries where !removedSet.contains(entry.id) {
                try self.updateEntryRow(handle, entry: entry, sortSeq: self.entrySeqByID[entry.id] ?? 0)
            }
            if !removed.isEmpty {
                try self.deleteEntryRows(handle, ids: removed)
            }
        }
        for rid in removed { entrySeqByID.removeValue(forKey: rid) }
        state = next
        deletePayloads(removed)
        notifyMutation()
    }

    func setPinned(id: String, pinboardID: String, pinned: Bool) throws {
        guard let index = state.entries.firstIndex(where: { $0.id == id }),
              pinboards.contains(where: { $0.id == pinboardID }) else {
            throw error("条目或收藏夹不存在。")
        }
        guard state.entries[index].pinboardIDs.contains(pinboardID) != pinned else { return }
        var next = state
        next.entries[index].pinboardIDs.removeAll { $0 == pinboardID }
        if pinned {
            next.entries[index].pinboardIDs.append(pinboardID)
            appendPinOrder(next.entries[index], to: &next)
        } else if let boardIndex = next.pinboards.firstIndex(where: { $0.id == pinboardID }) {
            next.pinboards[boardIndex].itemOrder?.removeAll { $0 == id }
        }
        let updated = next.entries[index]
        let seq = entrySeqByID[id] ?? 0
        try performTransaction { handle in
            try self.updateEntryRow(handle, entry: updated, sortSeq: seq)
            try self.replacePinboardsRows(handle, pinboards: next.pinboards)
        }
        state = next
        notifyMutation()
    }

    func remove(ids: [String]) throws {
        guard !ids.isEmpty else { return }
        let removed = Set(ids)
        var next = state
        next.entries.removeAll { removed.contains($0.id) }
        for index in next.pinboards.indices {
            next.pinboards[index].itemOrder?.removeAll { removed.contains($0) }
        }
        // Commit database deletion BEFORE unlinking external payload files.
        try performTransaction(durableSecurityCommit: true) { handle in
            try self.deleteEntryRows(handle, ids: ids)
            try self.replacePinboardsRows(handle, pinboards: next.pinboards)
        }
        for id in ids {
            entrySeqByID.removeValue(forKey: id)
            pendingOCR.removeValue(forKey: id)
        }
        state = next
        deletePayloads(ids)
        // User-initiated record deletion also removes any pre-migration archive containing old copies.
        if FileManager.default.fileExists(atPath: migrationBackupURL.path) {
            try? FileManager.default.removeItem(at: migrationBackupURL)
        }
        notifyMutation()
    }

    func clear(includePinned: Bool = false) throws {
        try remove(ids: entries.filter { includePinned || $0.pinboardIDs.isEmpty }.map(\.id))
    }

    private func prune(_ value: inout LegacyClipboardStateV1) -> [String] {
        guard value.settings.retentionDays > 0 else { return [] }
        let oldest = Date().addingTimeInterval(-Double(value.settings.retentionDays) * 86400)
        let removed = value.entries.filter { $0.updatedAt < oldest && $0.pinboardIDs.isEmpty }.map(\.id)
        let ids = Set(removed)
        value.entries.removeAll { ids.contains($0.id) }
        return removed
    }

    private func deletePayloads(_ ids: [String]) {
        for id in ids {
            if let url = try? payloadURL(id) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: - Version-Tokenized Background OCR (In-Place Backfill Without Reordering)

    func applyRecognizedOCRForTesting(entryID: String, contentVersion: UInt64, fingerprint: String, text: String) throws {
        try applyOCRResult(entryID: entryID, contentVersion: contentVersion, fingerprint: fingerprint, text: text)
    }

    private func applyOCRResult(entryID: String, contentVersion: UInt64, fingerprint: String, text: String) throws {
        guard !text.isEmpty,
              let index = state.entries.firstIndex(where: {
                  $0.id == entryID && $0.contentVersion == contentVersion && $0.fingerprint == fingerprint
              }) else {
            return
        }
        let liveEntry = state.entries[index]
        // Evaluate against LIVE entry source and LIVE privacy rules!
        if shouldIgnore(text, sourceBundleID: liveEntry.sourceBundleID) {
            try remove(ids: [entryID])
            return
        }
        var next = state
        // Backfill ocrText in place: preserve updatedAt, sortSeq, and exact list order!
        next.entries[index].ocrText = text
        let updated = next.entries[index]
        try performTransaction { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                handle,
                "UPDATE entries SET ocr_text = ?1 WHERE id = ?2 AND content_version = ?3 AND fingerprint = ?4;",
                -1, &stmt, nil
            ) == SQLITE_OK else {
                throw self.error("无法更新图片识别文字。")
            }
            defer { sqlite3_finalize(stmt) }
            try ClipboardSQLiteBridge.bindUTF8(stmt, index: 1, text)
            try ClipboardSQLiteBridge.bindUTF8(stmt, index: 2, updated.id)
            sqlite3_bind_int64(stmt, 3, Int64(contentVersion))
            try ClipboardSQLiteBridge.bindUTF8(stmt, index: 4, fingerprint)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw self.error("保存图片识别文字失败。")
            }
        }
        state = next
        notifyMutation()
    }

    private func recognizeText(entry: ClipboardEntry, payload: [[ClipboardRepresentation]]) {
        if let active = pendingOCR[entry.id], active.contentVersion == entry.contentVersion { return }
        guard let representation = payload.flatMap({ $0 }).first(where: {
            [NSPasteboard.PasteboardType.png.rawValue, NSPasteboard.PasteboardType.tiff.rawValue].contains($0.type)
        }) else { return }

        let token = OCRTaskToken(contentVersion: entry.contentVersion, attemptID: UUID())
        pendingOCR[entry.id] = token
        let entryID = entry.id
        let expectedFingerprint = entry.fingerprint
        let data = representation.data

        ocrQueue.async { [weak self] in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = true
            do {
                try VNImageRequestHandler(data: data).perform([request])
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.pendingOCR[entryID] == token else { return }
                    self.pendingOCR.removeValue(forKey: entryID)
                }
                return
            }
            let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            DispatchQueue.main.async {
                guard let self, self.pendingOCR[entryID] == token else { return }
                self.pendingOCR.removeValue(forKey: entryID)
                do {
                    try self.applyOCRResult(
                        entryID: entryID,
                        contentVersion: token.contentVersion,
                        fingerprint: expectedFingerprint,
                        text: text
                    )
                } catch {
                    self.lastError = error.localizedDescription
                    self.onChange?()
                }
            }
        }
    }
}
