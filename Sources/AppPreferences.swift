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
