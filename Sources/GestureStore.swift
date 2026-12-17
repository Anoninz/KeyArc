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
    let name: String
    let label: String
    var index: Int = 0
    var output: String? = nil

    var title: String {
        let key = L(label)
        return name.isEmpty ? key : "\(name) · \(key)"
    }
}

struct GestureDocument {
    static let emptyText = "{\n  \"excludedApps\" : [],\n  \"gestures\" : []\n}\n"
    private static let screenSharingBundleID = "com.apple.ScreenSharing"

    private struct FilePayload: Codable {
        let gestures: [GestureDraft]
        let excludedApps: [String]?
        let allowScreenSharingGestures: Bool?
    }

    let text: String?
    let entries: [GestureDraft]
    let excludedApps: [String]
    let excludedBundleIDs: Set<String>
    let compiled: [String: GestureAction]
    let manualExcludedApps: [String]
    let manualExcludedBundleIDs: Set<String>
    let allowScreenSharingGestures: Bool
    private let hasCanonicalFormat: Bool

    var defaultScreenSharingExclusion: Bool {
        !allowScreenSharingGestures && !manualExcludedBundleIDs.contains(Self.screenSharingBundleID.lowercased())
    }

    init(text: String?, keyMap: KeyMap) throws {
        self.text = text
        let rawExcluded: [String]
        if let text {
            let data = Data(text.utf8)
            if let list = try? JSONDecoder().decode([GestureDraft].self, from: data) {
                entries = list
                rawExcluded = []
                allowScreenSharingGestures = false
                hasCanonicalFormat = false
            } else if let payload = try? JSONDecoder().decode(FilePayload.self, from: data) {
                entries = payload.gestures
                rawExcluded = payload.excludedApps ?? []
                allowScreenSharingGestures = payload.allowScreenSharingGestures == true
                hasCanonicalFormat = payload.excludedApps != nil
            } else {
                throw RuleError("gestures.json 必须是 JSON 列表或包含 gestures 的配置对象，字段类型须正确。")
            }
        } else {
            entries = []
            rawExcluded = []
            allowScreenSharingGestures = false
            hasCanonicalFormat = false
        }
        var normalizedExcluded: [String] = []
        var excludedSet: Set<String> = []
        for raw in rawExcluded {
            let bundleID = try Self.normalizeBundleID(raw)
            if excludedSet.insert(bundleID.lowercased()).inserted {
                normalizedExcluded.append(bundleID)
            }
        }
        // Only explicit exclusions belong in the shared configuration file.
        manualExcludedApps = normalizedExcluded
        manualExcludedBundleIDs = excludedSet
        if !allowScreenSharingGestures, excludedSet.insert(Self.screenSharingBundleID.lowercased()).inserted {
            normalizedExcluded.append(Self.screenSharingBundleID)
        }
        excludedApps = normalizedExcluded
        excludedBundleIDs = excludedSet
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
                    actions[entry.gesture] = GestureAction(target: target, name: name, label: label, index: index,
                                                          output: output.keyText ?? output.mediaName)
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
        case .setEnabled(let index, let enabled):
            guard entries.indices.contains(index) else { throw ConfigurationFileIssue.changed }
            updated[index].enabled = enabled ? nil : false
        }
        return try replacing(entries: updated, excludedApps: manualExcludedApps,
                             allowScreenSharingGestures: allowScreenSharingGestures, keyMap: keyMap)
    }

    func importing(_ examples: GestureDocument, keyMap: KeyMap) throws -> GestureDocument {
        let existing = Set(entries.map(\.gesture))
        return try replacing(entries: entries + examples.entries.filter { !existing.contains($0.gesture) },
                             excludedApps: manualExcludedApps,
                             allowScreenSharingGestures: allowScreenSharingGestures, keyMap: keyMap)
    }

    func addingExcludedApp(_ rawBundleID: String, keyMap: KeyMap) throws -> GestureDocument {
        let bundleID = try Self.normalizeBundleID(rawBundleID)
        if excludedBundleIDs.contains(bundleID.lowercased()) {
            throw RuleError("这个应用已在排除列表中。")
        }
        let allowsScreenSharing = allowScreenSharingGestures && bundleID.lowercased() != Self.screenSharingBundleID.lowercased()
        return try replacing(entries: entries, excludedApps: manualExcludedApps + [bundleID],
                             allowScreenSharingGestures: allowsScreenSharing, keyMap: keyMap)
    }

    func removingExcludedApp(_ rawBundleID: String, keyMap: KeyMap) throws -> GestureDocument {
        let target = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard excludedBundleIDs.contains(target) else { throw ConfigurationFileIssue.changed }
        let updated = manualExcludedApps.filter { $0.lowercased() != target }
        let allowsScreenSharing = allowScreenSharingGestures || target == Self.screenSharingBundleID.lowercased()
        return try replacing(entries: entries, excludedApps: updated,
                             allowScreenSharingGestures: allowsScreenSharing, keyMap: keyMap)
    }

    func settingManualExclusion(_ rawBundleID: String, excluded: Bool, keyMap: KeyMap) throws -> GestureDocument {
        let bundleID = try Self.normalizeBundleID(rawBundleID)
        let id = bundleID.lowercased()
        let hasManualEntry = manualExcludedBundleIDs.contains(id)
        if excluded && hasManualEntry { throw RuleError("这个应用已在排除列表中。") }
        if !excluded && !hasManualEntry { throw ConfigurationFileIssue.changed }
        let updated = excluded ? manualExcludedApps + [bundleID] : manualExcludedApps.filter { $0.lowercased() != id }
        return try replacing(entries: entries, excludedApps: updated,
                             allowScreenSharingGestures: allowScreenSharingGestures, keyMap: keyMap)
    }

    private func replacing(entries updatedEntries: [GestureDraft], excludedApps updatedExcluded: [String],
                           allowScreenSharingGestures allowsScreenSharing: Bool,
                           keyMap: KeyMap) throws -> GestureDocument {
        guard !hasCanonicalFormat || updatedEntries != entries || updatedExcluded != manualExcludedApps
                || allowsScreenSharing != allowScreenSharingGestures else { return self }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(FilePayload(gestures: updatedEntries, excludedApps: updatedExcluded,
                                                  allowScreenSharingGestures: allowsScreenSharing ? true : nil))
        let text = String(decoding: data, as: UTF8.self) + "\n"
        return try GestureDocument(text: text, keyMap: keyMap)
    }

    static func normalizeBundleID(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw RuleError("请输入有效的应用 Bundle ID（不能包含空格）。")
        }
        return trimmed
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
    var problem: ConfigurationProblem?

    var editorData: [String: Any] {
        ["path": url?.path ?? "", "ready": document != nil, "revision": document?.text ?? "",
         "entries": document?.entries.map(\.editorData) ?? [],
         "excludedApps": document?.excludedApps ?? [],
         "manualExcludedApps": document?.manualExcludedApps ?? [],
         "defaultScreenSharingExclusion": document?.defaultScreenSharingExclusion ?? false,
         "problem": L(problem?.message ?? ""), "canReset": problem?.canReset ?? false]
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
            snapshot.document = try ConfigurationFile.validate { try GestureDocument(text: text, keyMap: keyMap) }
            snapshot.problem = nil
        } catch {
            let problem = ConfigurationProblem(error)
            if !force, problem == snapshot.problem { return false }
            snapshot.problem = problem
            NSLog("KeyArc gesture load error: %@", problem.message)
        }
        return true
    }

    func reset(path: String, completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            let result = Result {
                let file = try ConfigurationFile.selectedURL(self.snapshot.url, matching: path)
                let keyMap = self.keyMap
                do {
                    self.snapshot.document = try ConfigurationFile.reset(file, to: GestureDocument.emptyText) {
                        try GestureDocument(text: $0, keyMap: keyMap)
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

    func addExcludedApp(_ bundleID: String, at revision: DocumentRevision,
                        completion: @escaping (Result<Void, Error>) -> Void) {
        modify(at: revision, completion: completion) { document, keyMap in
            try document.addingExcludedApp(bundleID, keyMap: keyMap)
        }
    }

    func removeExcludedApp(_ bundleID: String, at revision: DocumentRevision,
                           completion: @escaping (Result<Void, Error>) -> Void) {
        modify(at: revision, completion: completion) { document, keyMap in
            try document.removingExcludedApp(bundleID, keyMap: keyMap)
        }
    }

    func setManualExclusion(_ bundleID: String, excluded: Bool, at revision: DocumentRevision,
                            completion: @escaping (Result<Void, Error>) -> Void) {
        modify(at: revision, completion: completion) { document, keyMap in
            try document.settingManualExclusion(bundleID, excluded: excluded, keyMap: keyMap)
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
