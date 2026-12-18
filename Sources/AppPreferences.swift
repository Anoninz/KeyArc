import Foundation

enum EditorPage: String, CaseIterable { case rules, mouse, sharing, inspector, settings, about }

struct AppBuild {
    static let current = AppBuild(info: Bundle.main.object(forInfoDictionaryKey: "KeyArcBuild") as? [String: Any] ?? [:])

    let info: [String: Any]
    var deviceSharing: Bool { info["deviceSharing"] as? Bool ?? false }

    var editorPages: [EditorPage] {
        EditorPage.allCases.filter { $0 != .sharing || deviceSharing }
    }

    func resolve(_ page: EditorPage) -> EditorPage {
        editorPages.contains(page) ? page : .settings
    }
}

// Main-thread close policy for the settings editor. Keep its WebView alive
// while already committed layout edits drain, even after a page switch.
final class EditorCloseGate {
    typealias Probe = (@escaping (Bool?) -> Void) -> Void
    typealias Schedule = (DispatchTimeInterval, DispatchWorkItem) -> Void

    private let sharing: Bool
    private let schedule: Schedule
    private var session: UInt64 = 0
    private var pending: (() -> Void)?
    private var timeout: DispatchWorkItem?
    private var retry: DispatchWorkItem?
    private var ending = false

    init(build: AppBuild, schedule: @escaping Schedule = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }) {
        sharing = build.deviceSharing
        self.schedule = schedule
    }

    func shouldClose(probe: @escaping Probe, close: @escaping () -> Void) -> Bool {
        guard sharing && !ending else { return true }
        guard pending == nil else { return false }
        session &+= 1
        let id = session
        pending = close
        // Independent of JavaScript completion, including a hung Web process.
        let limit = DispatchWorkItem { [weak self] in self?.finish(id) }
        timeout = limit
        schedule(.milliseconds(2500), limit)
        poll(id, probe)
        return false
    }

    private func poll(_ id: UInt64, _ probe: @escaping Probe) {
        guard session == id, pending != nil else { return }
        probe { [weak self] ready in
            guard let self, self.session == id, self.pending != nil else { return }
            if ready != false { self.finish(id); return }
            let work = DispatchWorkItem { [weak self] in self?.poll(id, probe) }
            self.retry = work
            self.schedule(.milliseconds(60), work)
        }
    }

    private func finish(_ id: UInt64) {
        guard session == id, let close = pending else { return }
        cancel()
        close()
    }

    func cancel() {
        pending = nil
        retry?.cancel()
        retry = nil
        timeout?.cancel()
        timeout = nil
    }

    func documentEnded() { finish(session) }

    func terminate() {
        ending = true
        cancel()
    }
}

enum AppPreferences {
    private static let legacyDomain = "local.keyremap.KeyRemap"
    private static let migrationKey = "didMigrateKeyArcPreferences"
    private static let transferableKeys = [
        "rulesFilePath", "remappingEnabled", "reverseMouseScroll", "mouseGesturesEnabled",
        "showGestureOverlay", "showInMenuBar", "appLanguage", "editorPage", "hasOpenedEditor", "didMigrateRulesPath",
    ]

    static func migrateLegacyDefaults(into preferences: UserDefaults, from domain: String = legacyDomain) {
        guard !preferences.bool(forKey: migrationKey) else { return }
        let legacy = UserDefaults(suiteName: domain)?.persistentDomain(forName: domain) ?? [:]
        for key in transferableKeys where preferences.object(forKey: key) == nil {
            if let value = legacy[key] { preferences.set(value, forKey: key) }
        }
        preferences.set(true, forKey: migrationKey)
    }
}

enum RulesLocation {
    static func defaultURL(in home: URL) -> URL {
        home.appendingPathComponent(".configs/KeyArc/rules.json")
    }

    static func url(savedPath: String?, legacyURL: URL? = nil, home: URL) -> URL {
        if let savedPath, !savedPath.isEmpty { return URL(fileURLWithPath: savedPath) }
        let current = defaultURL(in: home)
        let previous = home.appendingPathComponent(".configs/KeyRemap/rules.json")
        return [current, previous].first { FileManager.default.fileExists(atPath: $0.path) } ?? legacyURL ?? current
    }
}
