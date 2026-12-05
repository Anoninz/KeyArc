import Foundation

enum SystemNaturalScroll {
    private static let key = "com.apple.swipescrolldirection" as CFString
    static let changeNotification = Notification.Name("SwipeScrollDirectionDidChangeNotification")

    static func read() -> Bool? {
        let domain = kCFPreferencesAnyApplication
        let user = kCFPreferencesCurrentUser
        let host = kCFPreferencesAnyHost
        guard CFPreferencesSynchronize(domain, user, host) else { return nil }
        return resolve(CFPreferencesCopyValue(key, domain, user, host))
    }

    static func resolve(_ value: CFPropertyList?) -> Bool? {
        // A missing global setting uses macOS's default of natural scrolling.
        guard let value else { return true }
        guard CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value as? Bool
    }
}
