import Foundation

enum AppLanguage: String {
    case system, en, zhHans = "zh-Hans"

    func resolved(preferred: [String] = Locale.preferredLanguages) -> AppLanguage {
        guard self == .system else { return self }
        let first = preferred.first?.lowercased() ?? ""
        return first.hasPrefix("zh") ? .zhHans : .en
    }
}

enum AppText {
    static var selection: AppLanguage {
        AppLanguage(rawValue: UserDefaults.standard.string(forKey: "appLanguage") ?? "") ?? .system
    }

    private static let english: [String: String] = {
        guard let url = Bundle.main.url(forResource: "en", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let strings = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return strings
    }()

    private static let templates: [(NSRegularExpression, String)] = english.keys.sorted {
        $0.count == $1.count ? $0 < $1 : $0.count > $1.count
    }.compactMap { key in
        guard key.contains("{0}") else { return nil }
        var pattern = NSRegularExpression.escapedPattern(for: key)
        for index in 0..<3 {
            pattern = pattern.replacingOccurrences(of: NSRegularExpression.escapedPattern(for: "{\(index)}"), with: "(.*?)")
        }
        guard let expression = try? NSRegularExpression(pattern: "^" + pattern + "$", options: .dotMatchesLineSeparators),
              let translation = english[key] else { return nil }
        return (expression, translation)
    }

    // Translate stored source messages at display time, including nested validation errors.
    static func localize(_ source: String) -> String {
        guard selection.resolved() == .en else { return source }
        return translate(source)
    }

    private static func translate(_ source: String) -> String {
        if let value = english[source] { return value }
        for (expression, translation) in templates {
            let range = NSRange(source.startIndex..., in: source)
            guard let match = expression.firstMatch(in: source, range: range) else { continue }
            var result = translation
            for index in 1..<match.numberOfRanges {
                if let part = Range(match.range(at: index), in: source) {
                    result = result.replacingOccurrences(of: "{\(index - 1)}", with: translate(String(source[part])))
                }
            }
            return result
        }
        return source
    }
}

func L(_ source: String) -> String { AppText.localize(source) }

enum RulesLocation {
    static func url(savedPath: String?, legacyURL: URL? = nil, home: URL) -> URL {
        if let savedPath, !savedPath.isEmpty { return URL(fileURLWithPath: savedPath) }
        return legacyURL ?? home.appendingPathComponent(".configs/KeyRemap/rules.json")
    }
}
