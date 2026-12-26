import Cocoa
import CoreText
import Darwin
import SQLite3

let root = FileManager.default.temporaryDirectory.appendingPathComponent("rightclick-clipboard-tests-" + UUID().uuidString)
let board = NSPasteboard(name: NSPasteboard.Name("rightclick.tests." + UUID().uuidString))
defer { try? FileManager.default.removeItem(at: root); board.releaseGlobally() }
var checks = 0
func check(_ condition: Bool, _ message: String) {
    checks += 1
    if !condition { fatalError("FAIL: " + message) }
}
func expectFailure(_ message: String, _ body: () throws -> Void) {
    do { try body(); fatalError("FAIL expected error: " + message) } catch { checks += 1 }
}
func setText(_ text: String) {
    board.clearContents(); board.setString(text, forType: .string)
}
func setItems(_ items: [NSPasteboardItem]) {
    board.clearContents(); check(board.writeObjects(items), "write named pasteboard fixture")
}

let store = ClipboardStore(directory: root)
check(!store.settings.enabled, "recording is opt-in")
check(store.settings.retentionDays == 30, "history defaults to thirty days")
check(!store.settings.mcpEnabled && !store.settings.mcpIncludeHistory, "MCP is opt-in and excludes history")
check(!FileManager.default.fileExists(atPath: root.path), "opening empty store does not create files")
setText("existing content")
check(try store.capture(from: board) == nil, "disabled recording ignores capture")
var settings = store.settings; settings.enabled = true
try store.updateSettings(settings)
var captureCount = 0
store.onCapture = { _ in captureCount += 1 }
let first = try store.capture(from: board, sourceApp: "Editor", sourceBundleID: "test.editor")!
check(first.text == "existing content" && first.kind == "text", "captures text and metadata")
check(first.sourceApp == "Editor", "captures source app")
let again = try store.capture(from: board, sourceApp: "Editor", sourceBundleID: "test.editor")!
check(again.id == first.id && store.entries.count == 1 && captureCount == 2, "dedup preserves identity and notifies stack on recopy")

let pin = try store.addPinboard(name: "工作")
try store.setPinned(id: first.id, pinboardID: pin.id, pinned: true)
try store.renamePinboard(id: pin.id, name: "常用")
setText("https://example.com/docs")
let link = try store.capture(from: board, sourceApp: "Browser", sourceBundleID: "test.browser")!
check(link.kind == "link", "recognizes links")
setText("123456")
check(try store.capture(from: board)!.kind == "text", "OTP is not a color")
setText("#12aBcF")
check(try store.capture(from: board)!.kind == "color", "recognizes explicit hex color")
check(store.query(text: "EXISTING", pinboardID: pin.id).map { $0.id } == [first.id], "case-insensitive search combines pinboard filter")
check(store.query(kind: "link", sourceBundleID: "test.browser").map { $0.id } == [link.id], "type and app filters compose")
check(store.query(since: Date().addingTimeInterval(10)).isEmpty, "date filter")

let beforePrivate = store.entries.count
setText("password")
check(try store.capture(from: board, sourceBundleID: "com.1password.1password") == nil, "default password manager ignored")
let concealed = NSPasteboardItem(); concealed.setString("secret", forType: .string)
concealed.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
setItems([concealed])
check(try store.capture(from: board) == nil, "concealed clipboard skipped")
let transient = NSPasteboardItem(); transient.setString("transient", forType: .string)
transient.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
setItems([transient])
check(try store.capture(from: board) == nil, "transient clipboard skipped")
settings.ignoredPatterns = ["token=[A-Za-z0-9]+"]
try store.updateSettings(settings)
setText("token=abcdef")
check(try store.capture(from: board) == nil && store.entries.count == beforePrivate, "privacy regex excludes matching content")
var invalid = settings; invalid.ignoredPatterns = ["["]
expectFailure("invalid regex rejected") { try store.updateSettings(invalid) }
check(store.settings.ignoredPatterns == settings.ignoredPatterns, "invalid settings do not replace previous config")
settings.paused = true; try store.updateSettings(settings)
setText("while paused")
check(try store.capture(from: board) == nil, "paused recording ignores copies")
settings.paused = false; try store.updateSettings(settings)

let rich = NSPasteboardItem()
rich.setString("Rich hello", forType: .string)
let rtf = Data("{\\rtf1\\ansi Rich \\b hello}".utf8)
rich.setData(rtf, forType: .rtf)
setItems([rich])
let richEntry = try store.capture(from: board)!
try store.write(id: richEntry.id, to: board)
check(board.data(forType: .rtf) == rtf, "rich text round-trips original RTF bytes")
try store.write(id: richEntry.id, to: board, plainText: true)
check(board.string(forType: .string) == "Rich hello" && board.data(forType: .rtf) == nil, "plain text removes formatting")

let path1 = root.appendingPathComponent("one.txt"), path2 = root.appendingPathComponent("two.txt")
try Data("one".utf8).write(to: path1)
try Data("two".utf8).write(to: path2)
let files = [path1, path2].map { url -> NSPasteboardItem in let item = NSPasteboardItem(); item.setString(url.absoluteString, forType: .fileURL); return item }
setItems(files)
let filesEntry = try store.capture(from: board)!
check(filesEntry.kind == "files" && store.fileURLs(id: filesEntry.id) == [path1, path2], "multiple file URLs retained without copying original files")
try store.write(id: filesEntry.id, to: board)
check(board.pasteboardItems?.count == 2, "restoring files preserves both pasteboard items")
check(store.query(text: "two.txt").contains { $0.id == filesEntry.id }, "file paths searchable")
try store.rename(id: filesEntry.id, title: "文件组")
check(store.fileURLs(id: filesEntry.id) == [path1, path2], "renaming files preserves payload")
try FileManager.default.removeItem(at: path2)
expectFailure("missing source file surfaced before writing") { try store.write(id: filesEntry.id, to: board) }
check(board.pasteboardItems?.count == 2, "missing file does not clear clipboard")
try Data("two".utf8).write(to: path2)

let snippet = try store.addText("Template body", title: "模板", pinboardID: pin.id)
try store.edit(id: snippet.id, text: "Edited template", title: "新模板")
check(store.query(text: "Edited 新模板").count == 1, "editing updates content and search metadata")
try store.write(ids: [first.id, snippet.id], to: board, plainText: true)
check(board.string(forType: .string) == "existing content\nEdited template", "multi-select combines text in requested order")
expectFailure("missing entry cannot clobber clipboard") { try store.write(id: UUID().uuidString, to: board) }
check(board.string(forType: .string) == "existing content\nEdited template", "failed write leaves clipboard unchanged")

let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Y9ZlS8AAAAASUVORK5CYII=")!
let imageItem = NSPasteboardItem(); imageItem.setData(png, forType: .png)
setItems([imageItem])
let imageEntry = try store.capture(from: board)!
check(imageEntry.kind == "image", "PNG classified as image")
try store.write(id: imageEntry.id, to: board)
check(board.data(forType: .png) == png, "PNG payload restored byte-for-byte")
expectFailure("cannot edit image as text") { try store.edit(id: imageEntry.id, text: "replace", title: "") }

let oversized = NSPasteboardItem(); oversized.setData(Data(repeating: 65, count: ClipboardStore.maximumCaptureBytes + 1), forType: .string)
setItems([oversized])
let beforeOversize = store.entries.count
expectFailure("oversized capture rejected") { _ = try store.capture(from: board) }
check(store.entries.count == beforeOversize, "oversized capture does not mutate history")

var pausedSettings = store.settings; pausedSettings.paused = true; try store.updateSettings(pausedSettings)
setText("Dragged while paused")
let imported = try store.importContent(from: board)!
check(imported.text == "Dragged while paused", "manual drag import works while capture paused")
let concealedImport = NSPasteboardItem(); concealedImport.setString("secret", forType: .string)
concealedImport.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
setItems([concealedImport])
check(try store.importContent(from: board) == nil, "manual import respects sensitive pasteboard marker")
pausedSettings.paused = false; try store.updateSettings(pausedSettings)
let missingPayload = try store.addText("payload will be missing")
try FileManager.default.removeItem(at: root.appendingPathComponent("payloads/" + missingPayload.id + ".plist"))
setText("keep clipboard")
expectFailure("missing payload raises error") { try store.write(id: missingPayload.id, to: board) }
check(board.string(forType: .string) == "keep clipboard", "missing payload does not clear clipboard")
try store.remove(ids: [missingPayload.id])

let reopened = ClipboardStore(directory: root)
check(reopened.entries.count == store.entries.count && reopened.lastError == nil, "history reopens from disk")
check(reopened.pinboards.first?.name == "常用", "pinboard rename persisted")
try reopened.write(id: richEntry.id, to: board)
check(board.data(forType: .rtf) == rtf, "payload survives process-style reopen")
let metadata = try Data(contentsOf: root.appendingPathComponent("clipboard.sqlite"))
check(metadata.range(of: png) == nil, "binary images are not embedded in SQLite metadata DB")
let tombstoneData = try Data(contentsOf: root.appendingPathComponent("state.json"))
check(ClipboardSQLiteBridge.isValidTombstoneData(tombstoneData), "state.json holds version-2 tombstone blocking legacy readers")
let mode = (try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as! NSNumber).intValue
let dbMode = (try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("clipboard.sqlite").path)[.posixPermissions] as! NSNumber).intValue
let fileMode = (try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("state.json").path)[.posixPermissions] as! NSNumber).intValue
check(mode == 0o700 && dbMode == 0o600 && fileMode == 0o600, "private storage permissions on directory, SQLite DB, and tombstone")
try reopened.clear()
check(Set(reopened.entries.map { $0.id }) == Set([first.id, snippet.id]), "clear history preserves pinned items")
try reopened.removePinboard(id: pin.id)
check(reopened.entries.allSatisfy { $0.pinboardIDs.isEmpty }, "deleting pinboard returns entries to history")
try reopened.clear(includePinned: true)
check(reopened.entries.isEmpty, "explicit all-clear deletes entries")

// Build a real legacy v1 state.json fixture (with expired + pinned entries and external payloads)
// to verify one-way v1 -> SQLite migration, isolated backup, tombstone creation, and retention pruning!
let retentionRoot = root.appendingPathComponent("retention")
try FileManager.default.createDirectory(at: retentionRoot.appendingPathComponent("payloads"), withIntermediateDirectories: true)
let oldID = UUID().uuidString
let pinnedOldID = UUID().uuidString
let retentionPinID = UUID().uuidString
let expiredTimestamp = Date().addingTimeInterval(-40 * 86400)
let dummyPayload = try PropertyListEncoder().encode([[ClipboardRepresentation(type: NSPasteboard.PasteboardType.string.rawValue, data: Data("old".utf8))]])
try dummyPayload.write(to: retentionRoot.appendingPathComponent("payloads/\(oldID).plist"))
try dummyPayload.write(to: retentionRoot.appendingPathComponent("payloads/\(pinnedOldID).plist"))
let legacyV1Fixture = LegacyClipboardStateV1(
    version: 1,
    entries: [
        ClipboardEntry(id: pinnedOldID, title: "pinned old", text: "pinned old", kind: "text",
                       sourceApp: "App", sourceBundleID: "app.test", createdAt: expiredTimestamp,
                       updatedAt: expiredTimestamp, pinboardIDs: [retentionPinID], ocrText: "", fingerprint: "fp-pinned"),
        ClipboardEntry(id: oldID, title: "old", text: "old", kind: "text",
                       sourceApp: "App", sourceBundleID: "app.test", createdAt: expiredTimestamp,
                       updatedAt: expiredTimestamp, pinboardIDs: [], ocrText: "", fingerprint: "fp-old")
    ],
    pinboards: [ClipboardPinboard(id: retentionPinID, name: "Keep", color: "5B8DEF", itemOrder: [pinnedOldID])],
    settings: ClipboardSettings()
)
try JSONEncoder().encode(legacyV1Fixture).write(to: retentionRoot.appendingPathComponent("state.json"), options: .atomic)
let retentionReloaded = ClipboardStore(directory: retentionRoot)
check(retentionReloaded.lastError == nil, "legacy v1 state.json migrates cleanly to SQLite")
check(FileManager.default.fileExists(atPath: retentionRoot.appendingPathComponent("clipboard.sqlite").path), "migration creates clipboard.sqlite")
check(FileManager.default.fileExists(atPath: retentionReloaded.migrationBackupURL.path), "migration archives v1 backup outside state.json")
check(ClipboardSQLiteBridge.isValidTombstoneData(try Data(contentsOf: retentionRoot.appendingPathComponent("state.json"))), "migration writes version-2 tombstone at state.json")
check(retentionReloaded.entries.map { $0.id } == [pinnedOldID], "read-only reopen hides expired history immediately after v1 migration")
var retentionSettings = retentionReloaded.settings; retentionSettings.retentionDays = 30
try retentionReloaded.updateSettings(retentionSettings)
check(retentionReloaded.entries.map { $0.id } == [pinnedOldID], "retention expires old history but preserves pinboard items")
check(!FileManager.default.fileExists(atPath: retentionRoot.appendingPathComponent("payloads/" + oldID + ".plist").path), "retention deletes expired binary payload")

let corruptRoot = root.appendingPathComponent("corrupt")
try FileManager.default.createDirectory(at: corruptRoot, withIntermediateDirectories: true)
let corrupted = Data("not JSON; preserve me".utf8)
try corrupted.write(to: corruptRoot.appendingPathComponent("state.json"))
let corrupt = ClipboardStore(directory: corruptRoot)
check(corrupt.lastError != nil, "corruption is surfaced")
expectFailure("corrupt store refuses writes") { _ = try corrupt.addText("overwrite") }
check(try Data(contentsOf: corruptRoot.appendingPathComponent("state.json")) == corrupted, "corruption does not overwrite original index")
expectFailure("path traversal rejected") { _ = try store.loadPayload(id: "../../config") }
// Real Vision OCR fixture: draw local text without using the user's clipboard or screen.
let context = CGContext(data: nil, width: 700, height: 140, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 700, height: 140))
let line = CTLineCreateWithAttributedString(NSAttributedString(string: "RightClick OCR 2026", attributes: [
    .font: NSFont.systemFont(ofSize: 44), .foregroundColor: NSColor.black
]))
context.textPosition = CGPoint(x: 25, y: 50); CTLineDraw(line, context)
let ocrPNG = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
let ocrItem = NSPasteboardItem(); ocrItem.setData(ocrPNG, forType: .png); setItems([ocrItem])
let ocrEntry = try store.capture(from: board)!
let deadline = Date().addingTimeInterval(45)
while store.query(text: "RightClick OCR").isEmpty && Date() < deadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
}
check(store.query(text: "RightClick OCR").contains { $0.id == ocrEntry.id }, "local Vision OCR makes image text searchable")
let advanced = ClipboardStore(directory: root.appendingPathComponent("advanced"))
var advancedSettings = advanced.settings; advancedSettings.enabled = true
advancedSettings.shortcuts = ["panel": ClipboardShortcut(keyCode: 9, modifiers: 256 | 2048, label: "⌥⌘V")]
try advanced.updateSettings(advancedSettings)
var duplicated = advancedSettings
duplicated.shortcuts?["stack"] = ClipboardShortcut(keyCode: 9, modifiers: 256 | 2048, label: "duplicate")
expectFailure("duplicate shortcuts rejected") { try advanced.updateSettings(duplicated) }
var noModifier = advancedSettings
noModifier.shortcuts = ["panel": ClipboardShortcut(keyCode: 9, modifiers: 512, label: "⇧V")]
expectFailure("shift-only global shortcut rejected") { try advanced.updateSettings(noModifier) }
var unsupported = advancedSettings
unsupported.shortcuts = ["panel": ClipboardShortcut(keyCode: 999, modifiers: 256, label: "bad")]
expectFailure("invalid key code rejected") { try advanced.updateSettings(unsupported) }
check(ClipboardStore(directory: root).settings.shortcuts == nil, "older JSON without shortcut property loads defaults")

let bold = NSAttributedString(string: "Bold template", attributes: [.font: NSFont.boldSystemFont(ofSize: 18), .foregroundColor: NSColor.red])
let richTemplate = try advanced.editRichText(attributedText: bold, title: "Rich template")
let restored = try advanced.attributedText(id: richTemplate.id)
let restoredFont = restored.attribute(.font, at: 0, effectiveRange: nil) as! NSFont
check(NSFontManager.shared.traits(of: restoredFont).contains(.boldFontMask), "rich text editing preserves bold attributes")
let other = try advanced.addText("next")
try advanced.write(ids: [richTemplate.id, other.id], to: board)
check(board.string(forType: .string) == "Bold template\nnext", "formatted multi-copy includes combined plain fallback")
let combined = NSAttributedString(rtf: board.data(forType: .rtf)!, documentAttributes: nil)!
let combinedFont = combined.attribute(.font, at: 0, effectiveRange: nil) as! NSFont
check(NSFontManager.shared.traits(of: combinedFont).contains(.boldFontMask), "multi-copy retains original rich text attributes")
let changed = try advanced.editRichText(id: richTemplate.id, attributedText: NSAttributedString(string: "changed", attributes: [.font: NSFontManager.shared.convert(NSFont.systemFont(ofSize: 16), toHaveTrait: .italicFontMask)]), title: "Edited")
check(changed.id == richTemplate.id && changed.text == "changed", "rich edit preserves identity")
let rtfdOnly = NSPasteboardItem()
rtfdOnly.setData(try bold.data(from: NSRange(location: 0, length: bold.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]), forType: .rtfd)
setItems([rtfdOnly])
let rtfdEntry = try advanced.capture(from: board)!
check(rtfdEntry.text == "Bold template", "RTFD-only content has searchable plain fallback")
try advanced.write(id: rtfdEntry.id, to: board, plainText: true)
check(board.string(forType: .string) == "Bold template", "RTFD-only content supports plain text paste")

let rotationItem = NSPasteboardItem(); rotationItem.setData(ocrPNG, forType: .png); setItems([rotationItem])
let rotationEntry = try advanced.capture(from: board)!
let rotationPin = try advanced.addPinboard(name: "Images")
try advanced.setPinned(id: rotationEntry.id, pinboardID: rotationPin.id, pinned: true)
try advanced.rename(id: rotationEntry.id, title: "Keep image title")
try advanced.rotateImage(id: rotationEntry.id)
let rotated = advanced.image(id: rotationEntry.id)!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
check(rotated.width == 140 && rotated.height == 700, "image rotation swaps pixel dimensions")
check(advanced.entries.first { $0.id == rotationEntry.id }?.pinboardIDs == [rotationPin.id], "rotation preserves pinboard membership")
check(advanced.entries.first { $0.id == rotationEntry.id }?.title == "Keep image title", "rotation preserves custom title")
try advanced.rotateImage(id: rotationEntry.id, clockwise: false)
let unrotated = advanced.image(id: rotationEntry.id)!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
check(unrotated.width == 700 && unrotated.height == 140, "counterclockwise rotation restores dimensions")

var scheduled = advanced.settings; scheduled.paused = true; scheduled.pausedUntil = Date().addingTimeInterval(0.1); scheduled.enabled = false
try advanced.updateSettings(scheduled)
advanced.startMonitoring()
let resumeDeadline = Date().addingTimeInterval(2)
while advanced.settings.paused && Date() < resumeDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
advanced.stopMonitoring()
check(!advanced.settings.paused && advanced.settings.pausedUntil == nil, "timed pause resumes automatically")
check(!advanced.settings.enabled, "scheduled resume does not enable disabled recording")
let orderedBoard = try advanced.addPinboard(name: "Ordered")
let secondBoard = try advanced.addPinboard(name: "Second")
try advanced.setPinboardColor(id: orderedBoard.id, color: "#a1B2c3")
check(advanced.pinboards.first { $0.id == orderedBoard.id }?.color == "A1B2C3", "pinboard hex color normalized")
expectFailure("invalid pinboard color rejected") { try advanced.setPinboardColor(id: orderedBoard.id, color: "xyz") }
try advanced.movePinboard(id: secondBoard.id, offset: -1)
check(advanced.pinboards.suffix(2).map { $0.id } == [secondBoard.id, orderedBoard.id], "pinboard order can move backward")
try advanced.movePinboard(id: secondBoard.id, offset: Int.max)
check(advanced.pinboards.last?.id == secondBoard.id, "pinboard movement clamps safely to end")
let orderedA = try advanced.addText("shared A", pinboardID: orderedBoard.id)
let orderedB = try advanced.addText("shared B", pinboardID: orderedBoard.id)
let orderedC = try advanced.editRichText(attributedText: NSAttributedString(string: "shared C"), title: "C", pinboardID: orderedBoard.id)
check(advanced.query(pinboardID: orderedBoard.id).map { $0.id } == [orderedA.id, orderedB.id, orderedC.id], "new pinned text and rich text append to board order")
try advanced.movePinnedItem(id: orderedC.id, pinboardID: orderedBoard.id, offset: -2)
check(advanced.query(text: "shared", pinboardID: orderedBoard.id).map { $0.id } == [orderedC.id, orderedA.id, orderedB.id], "search in pinboard preserves explicit order")
check(advanced.query(text: "shared").map { $0.id } == [orderedC.id, orderedB.id, orderedA.id], "history still sorts by copy time")
try advanced.setPinned(id: orderedC.id, pinboardID: orderedBoard.id, pinned: true)
check(advanced.query(pinboardID: orderedBoard.id).first?.id == orderedC.id, "idempotent pin does not reorder")
try advanced.setPinned(id: orderedC.id, pinboardID: orderedBoard.id, pinned: false)
check(advanced.pinboards.first { $0.id == orderedBoard.id }?.itemOrder?.contains(orderedC.id) == false, "unpin removes explicit order reference")
try advanced.setPinned(id: orderedC.id, pinboardID: orderedBoard.id, pinned: true)
check(advanced.query(pinboardID: orderedBoard.id).last?.id == orderedC.id, "repin appends at end")
try advanced.remove(ids: [orderedB.id])
check(advanced.pinboards.first { $0.id == orderedBoard.id }?.itemOrder?.contains(orderedB.id) == false, "deletion removes explicit order references")
let orderedReloaded = ClipboardStore(directory: advanced.directory)
check(orderedReloaded.pinboards.first { $0.id == orderedBoard.id }?.color == "A1B2C3", "pinboard color persists")
check(orderedReloaded.query(pinboardID: orderedBoard.id).map { $0.id } == [orderedA.id, orderedC.id], "pinboard item order persists")

let pdfData = NSMutableData()
let consumer = CGDataConsumer(data: pdfData as CFMutableData)!
var mediaBox = CGRect(x: 0, y: 0, width: 300, height: 200)
let pdfContext = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
for _ in 0..<2 { pdfContext.beginPDFPage(nil); pdfContext.fill(CGRect(x: 20, y: 20, width: 100, height: 100)); pdfContext.endPDFPage() }
pdfContext.closePDF()
let pdfItem = NSPasteboardItem(); pdfItem.setData(pdfData as Data, forType: .pdf); setItems([pdfItem])
let pdfEntry = try advanced.importContent(from: board)!
check(pdfEntry.kind == "image", "PDF is retained as previewable content")
expectFailure("PDF rotation cannot flatten pages") { try advanced.rotateImage(id: pdfEntry.id) }
check(try advanced.loadPayload(id: pdfEntry.id).flatMap { $0 }.first { $0.type == NSPasteboard.PasteboardType.pdf.rawValue }?.data == pdfData as Data, "rejected PDF rotation preserves original bytes")

// Reproduce a copy immediately before starting a queue, without waiting for the 0.5s timer.
// The injected named board ensures the monitor never reads or changes the user's clipboard.
let pendingBoard = NSPasteboard(name: NSPasteboard.Name("rightclick.pending-tests." + UUID().uuidString))
defer { pendingBoard.releaseGlobally() }
let pending = ClipboardStore(directory: root.appendingPathComponent("pending"), monitorPasteboard: pendingBoard)
var pendingSettings = pending.settings; pendingSettings.enabled = true
try pending.updateSettings(pendingSettings)
var queueActive = false
var queuedTexts = [String]()
var observedCopies = [ClipboardEntry]()
pending.onCapture = { entry in
    observedCopies.append(entry)
    if queueActive { queuedTexts.append(entry.text) }
}
pendingBoard.clearContents(); pendingBoard.setString("before queue X", forType: .string)
try pending.flushPendingCapture()
queueActive = true
check(pending.entries.map { $0.text } == ["before queue X"], "pre-queue copy is saved to ordinary history immediately")
check(queuedTexts.isEmpty, "pre-queue copy is not delivered to the new queue")
check(pendingBoard.string(forType: .string) == "before queue X", "flushing preserves the current clipboard content")
check(observedCopies.first?.sourceApp == "未知应用" && observedCopies.first?.sourceBundleID == "", "flush uses the store's tracked source instead of querying a new frontmost app")
try pending.flushPendingCapture()
check(observedCopies.count == 1 && queuedTexts.isEmpty, "next poll cannot add the already flushed copy to the queue")
pendingBoard.clearContents(); pendingBoard.setString("after queue A", forType: .string)
try pending.flushPendingCapture()
check(queuedTexts == ["after queue A"], "only copies after queue activation enter the new queue")
let savedX = pending.entries.first { $0.text == "before queue X" }!
try pending.write(id: savedX.id, to: pendingBoard)
try pending.flushPendingCapture()
check(observedCopies.count == 2 && queuedTexts == ["after queue A"], "writing a saved item back to the monitored board is not recaptured")
pendingBoard.clearContents(); pendingBoard.setString("after queue A", forType: .string)
try pending.flushPendingCapture()
check(queuedTexts == ["after queue A", "after queue A"], "intentional repeated copies remain separate queue events")

let retryBoard = NSPasteboard(name: NSPasteboard.Name("rightclick.retry-tests." + UUID().uuidString))
defer { retryBoard.releaseGlobally() }
let retryRoot = root.appendingPathComponent("pending-retry")
let retryStore = ClipboardStore(directory: retryRoot, monitorPasteboard: retryBoard)
var retrySettings = retryStore.settings; retrySettings.enabled = true
try retryStore.updateSettings(retrySettings)
retryStore.startMonitoring()
defer { retryStore.stopMonitoring() }
var retryNotifications = 0
retryStore.onChange = { retryNotifications += 1 }
let payloadDirectory = retryRoot.appendingPathComponent("payloads")
try FileManager.default.removeItem(at: payloadDirectory)
try Data("temporary storage failure".utf8).write(to: payloadDirectory)
retryBoard.clearContents(); retryBoard.setString("retry the pending copy", forType: .string)
expectFailure("pre-queue flush reports storage failure to its caller") { try retryStore.flushPendingCapture() }
check(retryBoard.string(forType: .string) == "retry the pending copy" && retryStore.entries.isEmpty, "failed flush preserves the unsaved clipboard instead of starting a queue")
RunLoop.current.run(until: Date().addingTimeInterval(0.65))
check(retryNotifications == 0, "timer does not repeatedly retry an unchanged failing clipboard")
try FileManager.default.removeItem(at: payloadDirectory)
try retryStore.flushPendingCapture()
check(retryStore.entries.map { $0.text } == ["retry the pending copy"], "failed pending copy remains eligible for retry without another copy action")

// Verify demand-driven monitoring stops idle 0.5s polling when disabled or paused,
// embedded U+0000 NUL fidelity, >64KiB tail edit/search, Foundation Unicode collation,
// A/B capture ordering with late versioned OCR, and cancellable async search.
let perfRoot = root.appendingPathComponent("sqlite-perf-semantics")
let perfBoard = NSPasteboard(name: NSPasteboard.Name("rightclick.perf-tests." + UUID().uuidString))
defer { perfBoard.releaseGlobally() }
let perfStore = ClipboardStore(directory: perfRoot, monitorPasteboard: perfBoard)
perfStore.startMonitoring()
check(!perfStore.isCapturePollingActive, "disabled store does not run background 0.5s pasteboard timer")
var perfSettings = perfStore.settings; perfSettings.enabled = true
try perfStore.updateSettings(perfSettings)
check(perfStore.isCapturePollingActive, "enabling capture starts pasteboard timer")
perfSettings.paused = true
try perfStore.updateSettings(perfSettings)
check(!perfStore.isCapturePollingActive, "pausing capture stops 0.5s pasteboard timer immediately")
perfSettings.paused = false
try perfStore.updateSettings(perfSettings)
check(perfStore.isCapturePollingActive, "resuming capture restarts pasteboard timer")
perfStore.stopMonitoring()
check(!perfStore.isCapturePollingActive, "stopMonitoring stops active timer")

let nulText = "prefix\0embedded-nul-target\0suffix"
let nulEntry = try perfStore.addText(nulText, title: "NUL\0Title")
let reopenedNul = ClipboardStore(directory: perfRoot)
check(reopenedNul.entries.first { $0.id == nulEntry.id }?.text == nulText, "SQLite preserves embedded U+0000 bytes losslessly")
check(reopenedNul.query(text: "embedded-nul-target").map(\.id) == [nulEntry.id], "search matches past embedded U+0000 bytes")

let longPrefix = String(repeating: "长文段落A1B2C3D4", count: 8000) // > 64 KiB UTF-8
let longEntry = try perfStore.addText(longPrefix + "_TAIL_ANCHOR_9981", title: "长文档")
check(perfStore.query(text: "TAIL_ANCHOR_9981").map(\.id) == [longEntry.id], "search hits keywords past 64 KiB")
try perfStore.edit(id: longEntry.id, text: "首字修改_" + longPrefix + "_TAIL_ANCHOR_9981", title: "长文档已改")
check(ClipboardStore(directory: perfRoot).entries.first { $0.id == longEntry.id }?.text.hasSuffix("_TAIL_ANCHOR_9981") == true,
      "editing a >64 KiB text preserves the full tail without preview truncation")

let eszett = try perfStore.addText("Straße")
let ligature = try perfStore.addText("ﬁsh")
perfBoard.clearContents(); perfBoard.setString("İ", forType: .string)
let dottedI = try perfStore.capture(from: perfBoard, sourceApp: "AppA", sourceBundleID: "app.a")!
check(perfStore.query(text: "STRASSE").contains { $0.id == eszett.id }, "Foundation localizedCaseInsensitiveContains matches Straße for STRASSE")
check(perfStore.query(text: "FISH").contains { $0.id == ligature.id }, "Foundation localizedCaseInsensitiveContains matches ﬁsh for FISH")
check(!perfStore.query(text: "i").contains { $0.id == dottedI.id }, "Foundation localizedCaseInsensitiveContains does not false-match İ for i")

// Copy A (image), then Copy B (text), then late OCR for A arrives: order stays [B, A], stale contentVersion rejected!
let imgItemA = NSPasteboardItem(); imgItemA.setData(png, forType: .png)
perfBoard.clearContents(); _ = perfBoard.writeObjects([imgItemA])
let entryA = try perfStore.capture(from: perfBoard, sourceApp: "AppA", sourceBundleID: "app.a")!
perfBoard.clearContents(); perfBoard.setString("Entry B newest", forType: .string)
let entryB = try perfStore.capture(from: perfBoard, sourceApp: "AppB", sourceBundleID: "app.b")!
check(perfStore.entries.prefix(2).map(\.id) == [entryB.id, entryA.id], "B precedes A after sequential copies")
try perfStore.applyRecognizedOCRForTesting(entryID: entryA.id, contentVersion: 999, fingerprint: entryA.fingerprint, text: "STALE_VERSION_OCR")
check(perfStore.query(text: "STALE_VERSION_OCR").isEmpty, "mismatched contentVersion OCR writeback is rejected")
try perfStore.applyRecognizedOCRForTesting(entryID: entryA.id, contentVersion: entryA.contentVersion, fingerprint: entryA.fingerprint, text: "LATE_VALID_OCR_A")
check(perfStore.entries.prefix(2).map(\.id) == [entryB.id, entryA.id], "late OCR backfill updates A in place without reordering [B, A]")
check(perfStore.query(text: "LATE_VALID_OCR_A").map(\.id) == [entryA.id], "late OCR text is persisted and searchable")

var asyncResults = [[String]]()
let g1 = perfStore.searchAsync(text: "STRASSE") { entries in asyncResults.append(entries.map(\.id)) }
let g2 = perfStore.searchAsync(text: "LATE_VALID_OCR_A") { entries in asyncResults.append(entries.map(\.id)) }
check(g2 > g1, "async search generation increments monotonically")
let asyncDeadline = Date().addingTimeInterval(3)
while asyncResults.isEmpty && Date() < asyncDeadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
}
check(asyncResults.last == [entryA.id], "latest async search generation delivers exact result")

// Verify SQLite BLOB pinboard_ids_json != X'5b5d' does not leak expired unpinned rows in searchAsync.
var retentionPerfSettings = perfStore.settings; retentionPerfSettings.retentionDays = 7
try perfStore.updateSettings(retentionPerfSettings)
let expiredCandidate = try perfStore.addText("RETENTION_BLOB_PROBE expired unpinned")
let pinnedCandidate = try perfStore.addText("RETENTION_BLOB_PROBE old pinned")
let perfBoardPin = try perfStore.addPinboard(name: "保留测试")
try perfStore.setPinned(id: pinnedCandidate.id, pinboardID: perfBoardPin.id, pinned: true)
do {
    var rawDB: OpaquePointer?
    let dbPath = perfRoot.appendingPathComponent("clipboard.sqlite").path
    check(sqlite3_open_v2(dbPath, &rawDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, "open perf sqlite for backdating")
    let tenDaysAgo = Date().addingTimeInterval(-10 * 86400).timeIntervalSinceReferenceDate
    _ = sqlite3_exec(rawDB, "UPDATE entries SET updated_at = \(tenDaysAgo) WHERE id IN ('\(expiredCandidate.id)', '\(pinnedCandidate.id)');", nil, nil, nil)
    sqlite3_close_v2(rawDB)
}
let reopenedPerf = ClipboardStore(directory: perfRoot)
var retentionSearchIDs: [String]?
_ = reopenedPerf.searchAsync(text: "RETENTION_BLOB_PROBE") { matches in
    retentionSearchIDs = matches.map(\.id)
}
let retentionDeadline = Date().addingTimeInterval(3)
while retentionSearchIDs == nil && Date() < retentionDeadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
}
check(retentionSearchIDs == [pinnedCandidate.id], "async SQLite search filters out expired unpinned BLOB=[] rows while keeping pinned rows")

// Verify Finder file:///.file/id=6571367.<ino> reference URLs are normalized to path URLs on capture
// so deleting/replacing the file still displays the filename and triggers the missing-file check on write().
let refFile = root.appendingPathComponent("finder-ref.txt")
try Data("finder reference".utf8).write(to: refFile)
let cfRef = CFURLCreateFileReferenceURL(nil, refFile as CFURL, nil)!.takeRetainedValue()
let rawRefString = CFURLGetString(cfRef)! as String
check(rawRefString.hasPrefix("file:///.file/id="), "CFURL produces real Finder file-reference URL")
let finderRefItem = NSPasteboardItem()
finderRefItem.setData(Data(rawRefString.utf8), forType: .fileURL)
perfBoard.clearContents(); _ = perfBoard.writeObjects([finderRefItem])
let capturedRef = try reopenedPerf.capture(from: perfBoard, sourceApp: "Finder", sourceBundleID: "com.apple.finder")!
try FileManager.default.removeItem(at: refFile)
check(reopenedPerf.fileURLs(id: capturedRef.id).first?.lastPathComponent == "finder-ref.txt",
      "deleted Finder file-reference copy retains its normalized file path URL")
expectFailure("pasting a deleted Finder file-reference copy fails closed instead of writing a dead inode reference") {
    try reopenedPerf.write(id: capturedRef.id, to: perfBoard)
}

// Verify a stray 0-byte clipboard.sqlite placeholder alongside a valid v1 state.json migrates cleanly without conflict.
let zeroByteRoot = root.appendingPathComponent("zero-byte-placeholder-migration")
try FileManager.default.createDirectory(at: zeroByteRoot, withIntermediateDirectories: true)
var zeroV1 = LegacyClipboardStateV1()
zeroV1.settings = ClipboardSettings(enabled: true, paused: false, retentionDays: 30, mcpEnabled: true, mcpIncludeHistory: true)
zeroV1.entries = [ClipboardEntry(
    id: UUID().uuidString, title: "v1 item", text: "survives 0-byte sqlite placeholder",
    kind: "text", sourceApp: "Notes", sourceBundleID: "com.apple.Notes",
    createdAt: Date(), updatedAt: Date(), pinboardIDs: [], ocrText: "", fingerprint: "fp-zero"
)]
try JSONEncoder().encode(zeroV1).write(to: zeroByteRoot.appendingPathComponent("state.json"))
try Data().write(to: zeroByteRoot.appendingPathComponent("clipboard.sqlite"))
let migratedFromZero = ClipboardStore(directory: zeroByteRoot)
check(migratedFromZero.lastError == nil && migratedFromZero.entries.map(\.text) == ["survives 0-byte sqlite placeholder"],
      "0-byte clipboard.sqlite placeholder does not block v1 state.json migration")

print("Clipboard core: \(checks) checks passed")
