import Foundation

struct GestureDraft: Codable, Equatable {
    let gesture: String
    var to: String?
    var media: String?
    var name: String?
    var enabled: Bool?

    var output: RuleOutput? {
        switch (to, media) {
        case (.some(let text), nil): return .key(text)
        case (nil, .some(let name)): return .media(name)
        default: return nil
        }
    }

    var editorData: [String: Any] {
        var data: [String: Any] = ["gesture": gesture, "enabled": enabled ?? true]
        data["name"] = name
        data["to"] = to
        data["media"] = media
        return data
    }
}

struct GestureAction {
    let target: KeyRule.Target
    let title: String
}

struct GestureDocument {
    let text: String?
    let entries: [GestureDraft]
    let compiled: [String: GestureAction]

    init(text: String?, keyMap: KeyMap) throws {
        self.text = text
        if let text {
            do {
                entries = try JSONDecoder().decode([GestureDraft].self, from: Data(text.utf8))
            } catch {
                throw RuleError("gestures.json 必须是 JSON 列表，每条手势的字段类型须正确。")
            }
        } else {
            entries = []
        }
        var actions: [String: GestureAction] = [:]
        var seen: Set<String> = []
        for (index, entry) in entries.enumerated() {
            do {
                let sequence = entry.gesture.compactMap { GestureDirection(rawValue: String($0)) }
                guard !sequence.isEmpty, sequence.count <= MouseGestureRecognizer.maxSteps,
                      sequence.count == entry.gesture.count,
                      zip(sequence, sequence.dropFirst()).allSatisfy({ $0 != $1 }) else {
                    throw RuleError("请选择 1–4 个方向，相邻方向不能相同。")
                }
                guard seen.insert(entry.gesture).inserted else { throw RuleError("这个手势已有规则。") }
                guard let output = entry.output else { throw RuleError("请选择一个快捷键或媒体键。") }
                let target = try output.compile(keyMap: keyMap)
                if entry.enabled ?? true {
                    let label = Self.outputLabel(output)
                    let name = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    actions[entry.gesture] = GestureAction(target: target, title: name.isEmpty ? label : "\(name) · \(label)")
                }
            } catch {
                throw RuleError("第 \(index + 1) 条手势：\(error.localizedDescription)")
            }
        }
        compiled = actions
    }

    func applying(_ change: EntryChange<GestureDraft>, keyMap: KeyMap) throws -> GestureDocument {
        var updated = entries
        switch change {
        case .save(nil, let draft):
            updated.append(draft)
        case .save(.some(let index), let draft):
            guard entries.indices.contains(index) else { throw ConfigurationFileIssue.changed }
            updated[index] = draft
        case .delete(let index):
            guard entries.indices.contains(index) else { throw ConfigurationFileIssue.changed }
            updated.remove(at: index)
        }
        return try replacingEntries(with: updated, keyMap: keyMap)
    }

    func importing(_ examples: GestureDocument, keyMap: KeyMap) throws -> GestureDocument {
        let existing = Set(entries.map(\.gesture))
        return try replacingEntries(with: entries + examples.entries.filter { !existing.contains($0.gesture) }, keyMap: keyMap)
    }

    private func replacingEntries(with updated: [GestureDraft], keyMap: KeyMap) throws -> GestureDocument {
        guard updated != entries else { return self }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(updated), as: UTF8.self) + "\n"
        return try GestureDocument(text: text, keyMap: keyMap)
    }

    private static func outputLabel(_ output: RuleOutput) -> String {
        switch output {
        case .media(let name): return MediaKey.label(for: name)
        case .key(let text):
            let symbols = ["cmd": "⌘", "ctrl": "⌃", "alt": "⌥", "shift": "⇧",
                           "command": "⌘", "control": "⌃", "option": "⌥"]
            return text.components(separatedBy: "+").map { symbols[$0] ?? $0.uppercased() }.joined()
        }
    }
}

struct GestureSnapshot {
    var url: URL?
    var document: GestureDocument?
    var problem: String?

    var editorData: [String: Any] {
        ["path": url?.path ?? "", "ready": document != nil, "revision": document?.text ?? "",
         "entries": document?.entries.map(\.editorData) ?? [], "problem": problem ?? ""]
    }
}

// Shares RuleStore's serial queue and folder watcher.
final class GestureStore {
    private let queue: DispatchQueue
    private var keyMap: KeyMap
    private(set) var snapshot: GestureSnapshot
    var didChange: (() -> Void)?

    init(queue: DispatchQueue, rules: RuleSnapshot) {
        self.queue = queue
        keyMap = rules.keyMap
        snapshot = GestureSnapshot(url: Self.gesturesURL(for: rules.url))
    }

    @discardableResult
    func load(rules: RuleSnapshot, force: Bool = false) -> Bool {
        let url = Self.gesturesURL(for: rules.url)
        let folderChanged = url != snapshot.url
        if folderChanged { snapshot = GestureSnapshot(url: url) }
        keyMap = rules.keyMap
        return reloadCurrent(force: force) || folderChanged
    }

    @discardableResult
    private func reloadCurrent(force: Bool = false) -> Bool {
        guard let url = snapshot.url else { return false }
        if force, let document = snapshot.document,
           let remapped = try? GestureDocument(text: document.text, keyMap: keyMap) {
            snapshot.document = remapped
        }
        do {
            let text = try ConfigurationFile.read(url)
            if !force, let document = snapshot.document, document.text == text, snapshot.problem == nil { return false }
            snapshot.document = try GestureDocument(text: text, keyMap: keyMap)
            snapshot.problem = nil
        } catch {
            let message = error.localizedDescription
            if !force, message == snapshot.problem { return false }
            snapshot.problem = message
            NSLog("KeyRemap gesture load error: %@", message)
        }
        return true
    }

    func update(_ change: EntryChange<GestureDraft>, at revision: DocumentRevision,
                completion: @escaping (Result<Void, Error>) -> Void) {
        modify(at: revision, completion: completion) { document, keyMap in
            try document.applying(change, keyMap: keyMap)
        }
    }

    func importExamples(from url: URL, at revision: DocumentRevision,
                        completion: @escaping (Result<Void, Error>) -> Void) {
        modify(at: revision, completion: completion) { document, keyMap in
            let examples = try GestureDocument(text: String(contentsOf: url, encoding: .utf8), keyMap: keyMap)
            return try document.importing(examples, keyMap: keyMap)
        }
    }

    private func modify(at revision: DocumentRevision, completion: @escaping (Result<Void, Error>) -> Void,
                        edit: @escaping (GestureDocument, KeyMap) throws -> GestureDocument) {
        queue.async {
            let result = Result {
                let file = try revision.checkPath(self.snapshot.url)
                let keyMap = self.keyMap
                let options: NSFileCoordinator.WritingOptions = revision.text.isEmpty ? [] : .forReplacing
                do {
                    self.snapshot.document = try ConfigurationFile.coordinateWrite(to: file, options: options) { target in
                        let current = try ConfigurationFile.readForWrite(target)
                        try revision.checkContents(current)
                        let document = try GestureDocument(text: current, keyMap: keyMap)
                        let updated = try edit(document, keyMap)
                        if let text = updated.text, text != current {
                            try ConfigurationFile.write(text, to: target, replacing: current)
                        }
                        return updated
                    }
                    self.snapshot.problem = nil
                } catch {
                    self.reloadCurrent()
                    throw error
                }
            }
            self.didChange?()
            DispatchQueue.main.async { completion(result) }
        }
    }

    private static func gesturesURL(for rulesURL: URL?) -> URL? {
        rulesURL?.deletingLastPathComponent().appendingPathComponent("gestures.json")
    }
}
