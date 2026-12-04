import CoreGraphics
import CoreServices
import Foundation

struct RuleDraft {
    let source: String
    let output: RuleOutput
    let allowExtraModifiers: Bool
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
                let output: RuleOutput
                // Older documents allow media to take precedence when both fields are present.
                if let media = entry["media"] as? String {
                    output = .media(media)
                } else if let to = entry["to"] as? String {
                    output = .key(to)
                } else {
                    throw RuleError("请选择目标按键。")
                }
                let target = try output.compile(keyMap: keyMap)
                let allowExtra = entry["allowExtraModifiers"] as? Bool ?? from.modifiers.isEmpty
                result[from.key, default: []].append(KeyRule(from: from, to: target, allowExtra: allowExtra))
            } catch {
                throw RuleError("第 \(index + 1) 条规则：\(error.localizedDescription)")
            }
        }
        return result
    }

    func applying(_ change: EntryChange<RuleDraft>, keyMap: KeyMap) throws -> RuleDocument {
        var updated = entries
        switch change {
        case .delete(let index):
            guard entries.indices.contains(index) else { throw ConfigurationFileIssue.changed }
            updated.remove(at: index)
        case .save(let index, let draft):
            if let index, !entries.indices.contains(index) { throw ConfigurationFileIssue.changed }
            let from = try Shortcut(draft.source, keyMap: keyMap)
            for (position, other) in entries.enumerated() where position != index {
                guard let name = other["from"] as? String else { continue }
                if try Shortcut(name, keyMap: keyMap) == from {
                    throw RuleError("这组按键已有规则，可以在列表里编辑那一条。")
                }
            }
            let previous = index.map { entries[$0] } ?? [:]
            var entry = previous
            entry["from"] = draft.source
            entry["to"] = draft.output.keyText
            entry["media"] = draft.output.mediaName
            entry["allowExtraModifiers"] = draft.allowExtraModifiers == from.modifiers.isEmpty ? nil : draft.allowExtraModifiers
            if NSDictionary(dictionary: previous).isEqual(to: entry) { return self }
            if let index { updated[index] = entry } else { updated.append(entry) }
        }
        let data = try JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys])
        let text = String(decoding: data, as: UTF8.self) + "\n"
        return try RuleDocument(text: text, keyMap: keyMap)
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
         "rules": document?.entries ?? [], "problem": problem ?? "", "keys": keyMap.names,
         "keysByANSIPosition": keyMap.namesByANSIPosition, "media": MediaKey.choices]
    }
}

final class RuleStore {
    enum FolderSelection { case opened, newFile }

    private let queue: DispatchQueue
    let gestures: GestureStore
    private var snapshot: RuleSnapshot
    private var stream: FSEventStreamRef?
    var onChange: ((RuleSnapshot, GestureSnapshot) -> Void)?

    init(snapshot: RuleSnapshot) {
        let queue = DispatchQueue(label: "local.keyremap.rules", qos: .userInitiated)
        self.queue = queue
        self.snapshot = snapshot
        gestures = GestureStore(queue: queue, rules: snapshot)
        gestures.didChange = { [weak self] in self?.publish() }
    }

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
            guard let text = try ConfigurationFile.read(file) else { return .newFile }
            let document = try RuleDocument(text: text, keyMap: self.snapshot.keyMap)
            self.open(file, document: document)
            return .opened
        }
    }

    func create(in folder: URL, example: URL?, completion: @escaping (Result<Void, Error>) -> Void) {
        perform(completion) {
            let file = folder.appendingPathComponent("rules.json")
            let document: RuleDocument
            do {
                document = try ConfigurationFile.coordinateWrite(to: file, options: []) { target in
                    let keyMap = self.snapshot.keyMap
                    if let existing = try ConfigurationFile.readForWrite(target) {
                        return try RuleDocument(text: existing, keyMap: keyMap)
                    }
                    let text = try example.map { try String(contentsOf: $0, encoding: .utf8) } ?? "[]\n"
                    let created = try RuleDocument(text: text, keyMap: keyMap)
                    try ConfigurationFile.write(text, to: target, replacing: nil)
                    return created
                }
            } catch ConfigurationFileIssue.changed {
                guard let text = try ConfigurationFile.read(file) else { throw ConfigurationFileIssue.changed }
                document = try RuleDocument(text: text, keyMap: self.snapshot.keyMap)
            }
            self.open(file, document: document)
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
        let rulesChanged = loadRules(force: force)
        let gesturesChanged = gestures.load(rules: snapshot, force: force)
        if force || rulesChanged || gesturesChanged { publish() }
    }

    private func loadRules(force: Bool) -> Bool {
        guard let file = snapshot.url else { return false }
        do {
            guard let text = try ConfigurationFile.read(file) else {
                throw ConfigurationFileIssue.missing(file.lastPathComponent)
            }
            guard force || snapshot.problem != nil || snapshot.document?.text != text else { return false }
            apply(try RuleDocument(text: text, keyMap: snapshot.keyMap))
        } catch {
            let message = error.localizedDescription
            guard force || message != snapshot.problem else { return false }
            NSLog("KeyRemap rule load error: %@", message)
            snapshot.problem = message
        }
        return true
    }

    func update(_ change: EntryChange<RuleDraft>, at revision: DocumentRevision,
                completion: @escaping (Result<Void, Error>) -> Void) {
        perform(completion) {
            let file = try revision.checkPath(self.snapshot.url)
            do {
                let keyMap = self.snapshot.keyMap
                let document = try ConfigurationFile.coordinateWrite(to: file, options: .forReplacing) { target in
                    let current = try ConfigurationFile.readForWrite(target)
                    try revision.checkContents(current)
                    guard let current else { throw ConfigurationFileIssue.changed }
                    let document = try RuleDocument(text: current, keyMap: keyMap)
                    let updated = try document.applying(change, keyMap: keyMap)
                    if updated.text != current {
                        try ConfigurationFile.write(updated.text, to: target, replacing: current)
                    }
                    return updated
                }
                self.apply(document)
                self.publish()
            } catch {
                self.loadCurrent()
                throw error
            }
        }
    }

    private func perform<T>(_ completion: @escaping (Result<T, Error>) -> Void, work: @escaping () throws -> T) {
        queue.async {
            let result = Result(catching: work)
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func open(_ url: URL, document: RuleDocument) {
        snapshot.url = url
        watchFolder()
        apply(document)
        loadCurrent(force: true)
    }

    private func apply(_ document: RuleDocument) {
        snapshot.document = document
        snapshot.problem = nil
        NSLog("KeyRemap loaded %d rules.", document.entries.count)
    }

    private func publish() {
        let state = snapshot
        let gestureState = gestures.snapshot
        DispatchQueue.main.async { [weak self] in self?.onChange?(state, gestureState) }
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
