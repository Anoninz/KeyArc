import Foundation

struct MouseRuleDraft: Codable, Equatable {
    let buttonNumber: Int
    var modifiers: [String]
    let allowExtraModifiers: Bool
    let to: String?
    let media: String?
    var name: String?
    var enabled: Bool

    var editorData: [String: Any] {
        var data: [String: Any] = ["buttonNumber": buttonNumber, "modifiers": modifiers,
                                   "allowExtraModifiers": allowExtraModifiers, "enabled": enabled]
        data["to"] = to
        data["media"] = media
        data["name"] = name
        return data
    }
}

struct MouseButtonRule {
    let index: Int
    let modifiers: Set<String>
    let allowExtraModifiers: Bool
    let target: KeyRule.Target
    let trace: RuleTrace

    func extraModifiers(in held: Set<String>) -> Set<String> {
        Modifiers.remaining(held, after: modifiers)
    }

    func matches(_ held: Set<String>) -> Bool {
        modifiers.allSatisfy { required in held.contains { Modifiers.matches($0, required) } }
            && (allowExtraModifiers || extraModifiers(in: held).isEmpty)
    }

    fileprivate var sidedModifierCount: Int {
        modifiers.filter { $0.hasPrefix("left") || $0.hasPrefix("right") }.count
    }
}

struct MouseRuleDocument {
    static let emptyText = "{\n  \"rules\" : [],\n  \"schemaVersion\" : 1\n}\n"

    private struct Version: Decodable { let schemaVersion: Int }
    private struct FilePayload: Encodable {
        let schemaVersion = 1
        let rules: [MouseRuleDraft]
    }

    enum FormatError: LocalizedError {
        case unsupportedVersion
        var errorDescription: String? { "这个版本的键芒无法读取此 mouse-rules.json 版本。" }
    }

    let revision = UUID()
    let text: String?
    let entries: [MouseRuleDraft]
    let compiled: [Int: [MouseButtonRule]]

    init(text: String?, keyMap: KeyMap) throws {
        self.text = text
        guard let text else {
            entries = []
            compiled = [:]
            return
        }

        let data = Data(text.utf8)
        let decoder = JSONDecoder()
        guard let version = try? decoder.decode(Version.self, from: data) else {
            throw RuleError("mouse-rules.json 必须包含 schemaVersion 和规则列表。")
        }
        guard version.schemaVersion == 1 else { throw FormatError.unsupportedVersion }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["rules"] as? [Any] else {
            throw RuleError("mouse-rules.json 必须包含 schemaVersion 和规则列表。")
        }

        var entries: [MouseRuleDraft] = []
        var compiled: [Int: [MouseButtonRule]] = [:]
        var seen: [Int: Set<Set<String>>] = [:]
        for (index, row) in rows.enumerated() {
            do {
                guard let data = try? JSONSerialization.data(withJSONObject: row, options: .fragmentsAllowed),
                      var entry = try? decoder.decode(MouseRuleDraft.self, from: data) else {
                    throw RuleError("无法读取鼠标按键规则，字段类型须正确。")
                }
                guard (2...Int(UInt32.max)).contains(entry.buttonNumber) else {
                    throw RuleError("请选择中键（按钮 3）或更高编号的鼠标按键。")
                }
                let names = try entry.modifiers.map(Modifiers.normalized)
                let modifiers = Set(names)
                // A group-wide modifier is redundant when that group also requires a side.
                guard modifiers.count == names.count, !modifiers.contains(where: { name in
                    modifiers.contains { $0 != name && Modifiers.matches($0, name) }
                }) else {
                    throw RuleError("同一修饰键不能重复，也不能同时要求任意侧和指定侧。")
                }
                guard seen[entry.buttonNumber, default: []].insert(modifiers).inserted else {
                    throw RuleError("这组鼠标按钮和修饰键已有规则。")
                }
                let output: RuleOutput
                switch (entry.to, entry.media) {
                case (.some(let to), nil): output = .key(to)
                case (nil, .some(let media)): output = .media(media)
                default: throw RuleError("请选择一个快捷键或媒体键。")
                }
                let target = try output.compile(keyMap: keyMap)
                entry.modifiers = names
                entries.append(entry)
                if entry.enabled {
                    compiled[entry.buttonNumber, default: []].append(MouseButtonRule(
                        index: index, modifiers: modifiers, allowExtraModifiers: entry.allowExtraModifiers,
                        target: target, trace: RuleTrace(index: index, name: entry.name, output: output)
                    ))
                }
            } catch {
                throw RuleError("第 \(index + 1) 条鼠标按键规则：\(error.localizedDescription)")
            }
        }
        self.entries = entries
        self.compiled = compiled.mapValues { candidates in
            candidates.sorted {
                if $0.modifiers.count != $1.modifiers.count { return $0.modifiers.count > $1.modifiers.count }
                if $0.sidedModifierCount != $1.sidedModifierCount { return $0.sidedModifierCount > $1.sidedModifierCount }
                if $0.allowExtraModifiers != $1.allowExtraModifiers { return !$0.allowExtraModifiers }
                return $0.index < $1.index
            }
        }
    }

    func match(buttonNumber: Int, held: Set<String>) -> MouseButtonRule? {
        compiled[buttonNumber]?.first { $0.matches(held) }
    }

    func applying(_ change: EntryChange<MouseRuleDraft>, keyMap: KeyMap) throws -> MouseRuleDocument {
        var updated = entries
        switch change {
        case .save(nil, let draft): updated.append(draft)
        case .save(.some(let index), let draft):
            guard updated.indices.contains(index) else { throw ConfigurationFileIssue.changed }
            updated[index] = draft
        case .delete(let index):
            guard updated.indices.contains(index) else { throw ConfigurationFileIssue.changed }
            updated.remove(at: index)
        case .setEnabled(let index, let enabled):
            guard updated.indices.contains(index) else { throw ConfigurationFileIssue.changed }
            updated[index].enabled = enabled
        }
        guard updated != entries else { return self }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(FilePayload(rules: updated))
        return try MouseRuleDocument(text: String(decoding: data, as: UTF8.self) + "\n", keyMap: keyMap)
    }
}

struct MouseRuleSnapshot {
    var url: URL?
    var document: MouseRuleDocument?
    var problem: ConfigurationProblem?

    var hasRules: Bool { document?.compiled.isEmpty == false }

    var editorData: [String: Any] {
        ["path": url?.path ?? "", "revision": document?.text ?? "", "ready": document != nil,
         "rules": document?.entries.map(\.editorData) ?? [], "hasActiveRules": hasRules,
         "problem": L(problem?.message ?? ""), "canReset": problem?.canReset ?? false]
    }
}

// Shares RuleStore's serial queue and folder watcher.
final class MouseRuleStore {
    private let queue: DispatchQueue
    private var keyMap: KeyMap
    private(set) var snapshot = MouseRuleSnapshot()
    var didChange: (() -> Void)?

    init(queue: DispatchQueue, keyMap: KeyMap) {
        self.queue = queue
        self.keyMap = keyMap
    }

    @discardableResult
    func load(rules: RuleSnapshot, force: Bool) -> Bool {
        let url = rules.url?.deletingLastPathComponent().appendingPathComponent("mouse-rules.json")
        let folderChanged = url != snapshot.url
        if folderChanged { snapshot = MouseRuleSnapshot(url: url) }
        keyMap = rules.keyMap
        return reloadCurrent(force: force) || folderChanged
    }

    @discardableResult
    private func reloadCurrent(force: Bool = false) -> Bool {
        guard let url = snapshot.url else { return false }
        if force, let document = snapshot.document,
           let remapped = try? MouseRuleDocument(text: document.text, keyMap: keyMap) {
            snapshot.document = remapped
        }
        do {
            let text = try ConfigurationFile.read(url)
            if !force, let document = snapshot.document, document.text == text, snapshot.problem == nil { return false }
            do {
                snapshot.document = try MouseRuleDocument(text: text, keyMap: keyMap)
            } catch let error as MouseRuleDocument.FormatError {
                throw error
            } catch {
                throw ConfigurationFileIssue.invalidContents(error.localizedDescription)
            }
            snapshot.problem = nil
        } catch {
            let problem = ConfigurationProblem(error)
            if !force, problem == snapshot.problem { return false }
            snapshot.problem = problem
        }
        return true
    }

    func update(_ change: EntryChange<MouseRuleDraft>, at revision: DocumentRevision,
                completion: @escaping (Result<Void, Error>) -> Void) {
        perform(completion) {
            let file = try revision.checkPath(self.snapshot.url)
            let options: NSFileCoordinator.WritingOptions = revision.text.isEmpty ? [] : .forReplacing
            self.snapshot.document = try ConfigurationFile.coordinateWrite(to: file, options: options) { target in
                let current = try ConfigurationFile.readForWrite(target)
                try revision.checkContents(current)
                let document = try MouseRuleDocument(text: current, keyMap: self.keyMap)
                let updated = try document.applying(change, keyMap: self.keyMap)
                if let text = updated.text, text != current {
                    try ConfigurationFile.write(text, to: target, replacing: current)
                }
                return updated
            }
            self.snapshot.problem = nil
        }
    }

    func reset(path: String, completion: @escaping (Result<Void, Error>) -> Void) {
        perform(completion) {
            let file = try ConfigurationFile.selectedURL(self.snapshot.url, matching: path)
            // The generic reset helper refuses replacement when its validator accepts the current file.
            // Treat other schema versions as readable for this check to protect newer configurations.
            self.snapshot.document = try ConfigurationFile.reset(file, to: MouseRuleDocument.emptyText) { text in
                do {
                    return try MouseRuleDocument(text: text, keyMap: self.keyMap)
                } catch is MouseRuleDocument.FormatError {
                    return try MouseRuleDocument(text: nil, keyMap: self.keyMap)
                }
            }
            self.snapshot.problem = nil
        }
    }

    private func perform(_ completion: @escaping (Result<Void, Error>) -> Void,
                         work: @escaping () throws -> Void) {
        queue.async {
            let result = Result {
                do { try work() }
                catch {
                    self.reloadCurrent()
                    throw error
                }
            }
            self.didChange?()
            DispatchQueue.main.async { completion(result) }
        }
    }
}
