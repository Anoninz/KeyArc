import CoreGraphics
import CoreServices
import Foundation

struct RuleError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct RuleDocument {
    let text: String
    let entries: [[String: Any]]
    let compiled: [CGKeyCode: [KeyRule]]

    init(text: String, keyMap: KeyMap) throws {
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else {
            throw RuleError("rules.json 的 JSON 格式有误。")
        }
        guard let entries = json as? [[String: Any]] else {
            throw RuleError("规则文件应该是一个 JSON 列表。")
        }
        self.text = text
        self.entries = entries
        compiled = try Self.compile(entries, keyMap: keyMap)
    }

    static func compile(_ entries: [[String: Any]], keyMap: KeyMap) throws -> [CGKeyCode: [KeyRule]] {
        var result: [CGKeyCode: [KeyRule]] = [:]
        for (index, entry) in entries.enumerated() {
            do {
                guard let source = entry["from"] as? String else {
                    throw RuleError("请选择原按键。")
                }
                let from = try Shortcut(source, keyMap: keyMap)
                let target: KeyRule.Target
                if let media = entry["media"] as? String {
                    guard let code = MediaKey.codes[media] else {
                        throw RuleError("未知媒体键「\(media)」。")
                    }
                    target = .media(code)
                } else if let to = entry["to"] as? String {
                    target = .key(try Shortcut(to, keyMap: keyMap))
                } else {
                    throw RuleError("请选择目标按键。")
                }
                let allowExtra = entry["allowExtraModifiers"] as? Bool ?? from.modifiers.isEmpty
                result[from.key, default: []].append(KeyRule(from: from, to: target, allowExtra: allowExtra))
            } catch {
                throw RuleError("第 \(index + 1) 条规则：\(error.localizedDescription)")
            }
        }
        return result
    }
}

struct RuleSnapshot {
    var url: URL?
    var keyMap: KeyMap
    var document: RuleDocument?
    var problem: String?

    var hasRules: Bool { document?.entries.isEmpty == false }

    var editorData: [String: Any] {
        ["path": url?.path ?? "", "ready": document != nil, "revision": document?.text ?? "",
         "rules": document?.entries ?? [], "problem": problem ?? "", "keys": keyMap.names, "media": MediaKey.choices]
    }
}

private enum RuleFileIssue: LocalizedError {
    case missing, downloading, changed

    var errorDescription: String? {
        switch self {
        case .missing: return "找不到 rules.json。请确认文件已经同步到这台 Mac。"
        case .downloading: return "正在等 iCloud 下载规则文件。"
        case .changed: return "规则文件刚刚更新，请重新读取后再试。"
        }
    }
}

final class RuleStore {
    enum FolderSelection { case opened, newFile }

    private let queue = DispatchQueue(label: "local.keyremap.rules", qos: .userInitiated)
    private var snapshot: RuleSnapshot
    private var stream: FSEventStreamRef?
    var onChange: ((RuleSnapshot) -> Void)?

    init(snapshot: RuleSnapshot) { self.snapshot = snapshot }

    deinit { stopWatching() }

    func start() {
        queue.async {
            self.watchFolder()
            self.loadCurrent()
        }
    }

    func selectFolder(_ folder: URL, completion: @escaping (Result<FolderSelection, Error>) -> Void) {
        perform(completion) {
            let file = folder.appendingPathComponent("rules.json")
            do {
                let document = try RuleDocument(text: self.read(file), keyMap: self.snapshot.keyMap)
                self.open(file, document: document)
                return .opened
            } catch RuleFileIssue.missing {
                return .newFile
            }
        }
    }

    func create(in folder: URL, example: URL?, completion: @escaping (Result<Void, Error>) -> Void) {
        perform(completion) {
            let file = folder.appendingPathComponent("rules.json")
            let existing: String?
            do {
                existing = try self.read(file)
            } catch RuleFileIssue.missing {
                existing = nil
            }
            if let existing {
                self.open(file, document: try RuleDocument(text: existing, keyMap: self.snapshot.keyMap))
                return
            }
            let text = try example.map { try String(contentsOf: $0, encoding: .utf8) } ?? "[]\n"
            let document = try RuleDocument(text: text, keyMap: self.snapshot.keyMap)
            do {
                try self.coordinateWrite(to: file, options: []) { target in
                    try Data(text.utf8).write(to: target, options: .withoutOverwriting)
                }
                self.open(file, document: document)
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                let document = try RuleDocument(text: self.read(file), keyMap: self.snapshot.keyMap)
                self.open(file, document: document)
            }
        }
    }

    func reload(completion: (() -> Void)? = nil) {
        queue.async {
            if self.stream == nil { self.watchFolder() }
            self.loadCurrent()
            if let completion { DispatchQueue.main.async { completion() } }
        }
    }

    func reloadLayout() {
        let keyMap = KeyMap.current()
        queue.async {
            self.snapshot.keyMap = keyMap
            if let document = self.snapshot.document,
               let remapped = try? RuleDocument(text: document.text, keyMap: keyMap) {
                self.snapshot.document = remapped
            }
            self.loadCurrent(force: true)
        }
    }

    private func loadCurrent(force: Bool = false) {
        guard let file = snapshot.url else {
            if force { publish() }
            return
        }
        do {
            let text = try read(file)
            guard force || snapshot.problem != nil || snapshot.document?.text != text else { return }
            apply(try RuleDocument(text: text, keyMap: snapshot.keyMap))
        } catch {
            let message = error.localizedDescription
            if force || message != snapshot.problem {
                NSLog("KeyRemap rule load error: %@", message)
                snapshot.problem = message
                publish()
            }
        }
    }

    func update(_ message: [String: Any], completion: @escaping (Result<Void, Error>) -> Void) {
        perform(completion) {
            guard let file = self.snapshot.url, message["path"] as? String == file.path else {
                throw RuleFileIssue.changed
            }
            do {
                let document = try self.coordinateWrite(to: file, options: .forReplacing) { target in
                    let current = try self.readAvailableFile(target)
                    let updated = try self.updateDocument(current, with: message)
                    if updated.text != current {
                        guard try self.readAvailableFile(target) == current else { throw RuleFileIssue.changed }
                        try Data(updated.text.utf8).write(to: target, options: .atomic)
                    }
                    return updated
                }
                self.apply(document)
            } catch {
                self.loadCurrent()
                throw error
            }
        }
    }

    private func updateDocument(_ current: String, with message: [String: Any]) throws -> RuleDocument {
        guard (message["revision"] as? String) == current else { throw RuleFileIssue.changed }
        let keyMap = snapshot.keyMap
        let document = try RuleDocument(text: current, keyMap: keyMap)

        var entries = document.entries
        let deleting = message["action"] as? String == "delete"
        let index: Int
        if message["index"] is NSNull, !deleting {
            index = entries.count
        } else if let value = message["index"] as? Int, entries.indices.contains(value) {
            index = value
        } else {
            throw RuleError("找不到这条规则。请重新读取。")
        }

        if deleting {
            entries.remove(at: index)
            return try encode(entries, keyMap: keyMap)
        }

        guard let draft = message["rule"] as? [String: Any],
              let source = draft["from"] as? String,
              let allowExtra = draft["allowExtraModifiers"] as? Bool else {
            throw RuleError("请选择原按键和目标按键。")
        }
        let from = try Shortcut(source, keyMap: keyMap)
        for (position, other) in entries.enumerated() where position != index {
            guard let name = other["from"] as? String else { continue }
            if try Shortcut(name, keyMap: keyMap) == from {
                throw RuleError("这组按键已有规则，可以在列表里编辑那一条。")
            }
        }

        let previous = entries.indices.contains(index) ? entries[index] : [:]
        var entry = previous
        entry["from"] = source
        if let media = draft["media"] as? String {
            entry["media"] = media
            entry["to"] = nil
        } else if let to = draft["to"] as? String {
            entry["to"] = to
            entry["media"] = nil
        } else {
            throw RuleError("请选择目标按键。")
        }
        entry["allowExtraModifiers"] = allowExtra == from.modifiers.isEmpty ? nil : allowExtra

        if NSDictionary(dictionary: previous).isEqual(to: entry) {
            return document
        }
        if index == entries.count { entries.append(entry) } else { entries[index] = entry }
        return try encode(entries, keyMap: keyMap)
    }

    private func encode(_ entries: [[String: Any]], keyMap: KeyMap) throws -> RuleDocument {
        let data = try JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted, .sortedKeys])
        let updated = String(decoding: data, as: UTF8.self) + "\n"
        return try RuleDocument(text: updated, keyMap: keyMap)
    }

    private func perform<T>(_ completion: @escaping (Result<T, Error>) -> Void, work: @escaping () throws -> T) {
        queue.async {
            let result = Result(catching: work)
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func read(_ url: URL) throws -> String {
        var coordinationError: NSError?
        var result: Result<String, Error>?
        do {
            try requestDownloadIfNeeded(url)
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { file in
                result = Result { try self.readAvailableFile(file) }
            }
            if let coordinationError { throw coordinationError }
            guard let result else { throw RuleError("暂时无法读取 rules.json。") }
            return try result.get()
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            if names.contains(".\(url.lastPathComponent).icloud") {
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                throw RuleFileIssue.downloading
            }
            if names.contains(url.lastPathComponent) { throw RuleFileIssue.changed }
            throw RuleFileIssue.missing
        }
    }

    private func requestDownloadIfNeeded(_ url: URL) throws {
        let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        if values?.isUbiquitousItem == true, values?.ubiquitousItemDownloadingStatus == .notDownloaded {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            throw RuleFileIssue.downloading
        }
    }

    private func readAvailableFile(_ url: URL) throws -> String {
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            throw RuleError("macOS 没有允许读取 rules.json。请重新选择规则文件夹。")
        } catch {
            throw error
        }
    }

    private func coordinateWrite<T>(to url: URL, options: NSFileCoordinator.WritingOptions, work: (URL) throws -> T) throws -> T {
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &coordinationError) { file in
            result = Result { try work(file) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw RuleError("暂时无法保存 rules.json。") }
        return try result.get()
    }

    private func open(_ url: URL, document: RuleDocument) {
        snapshot.url = url
        watchFolder()
        apply(document)
        loadCurrent()
    }

    private func apply(_ document: RuleDocument) {
        snapshot.document = document
        snapshot.problem = nil
        NSLog("KeyRemap loaded %d rules.", document.entries.count)
        publish()
    }

    private func publish() {
        let state = snapshot
        DispatchQueue.main.async { [weak self] in self?.onChange?(state) }
    }

    private func watchFolder() {
        stopWatching()
        guard let url = snapshot.url else { return }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let paths = [url.deletingLastPathComponent().path] as CFArray
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        guard let next = FSEventStreamCreate(
            kCFAllocatorDefault,
            { _, info, count, _, flags, _ in
                guard let info else { return }
                let store = Unmanaged<RuleStore>.fromOpaque(info).takeUnretainedValue()
                let rootChanged = UnsafeBufferPointer(start: flags, count: count).contains {
                    $0 & UInt32(kFSEventStreamEventFlagRootChanged) != 0
                }
                store.queue.async {
                    if rootChanged { store.watchFolder() }
                    store.loadCurrent()
                }
            },
            &context, paths, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.30, flags
        ) else { return }

        FSEventStreamSetDispatchQueue(next, queue)
        if FSEventStreamStart(next) {
            stream = next
        } else {
            FSEventStreamInvalidate(next)
            FSEventStreamRelease(next)
        }
    }

    private func stopWatching() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}
