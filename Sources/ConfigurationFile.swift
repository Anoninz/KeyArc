import Darwin
import Foundation

struct RuleError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum ConfigurationFileIssue: LocalizedError {
    case missing(String), downloading(String), changed

    var errorDescription: String? {
        switch self {
        case .missing(let name): return "找不到 \(name)。请确认文件已经同步到这台 Mac。"
        case .downloading(let name): return "正在等 iCloud 下载 \(name)。"
        case .changed: return "规则文件刚刚更新，请重新读取后再试。"
        }
    }
}

struct DocumentRevision {
    let path: String
    // Empty means the file did not exist when the editor opened.
    let text: String

    func checkPath(_ url: URL?) throws -> URL {
        guard let url, url.path == path else { throw ConfigurationFileIssue.changed }
        return url
    }

    func checkContents(_ current: String?) throws {
        guard current == (text.isEmpty ? nil : text) else { throw ConfigurationFileIssue.changed }
    }
}

enum EntryChange<Draft> {
    case save(index: Int?, Draft)
    case delete(index: Int)
}

enum RuleOutput {
    case key(String)
    case media(String)

    var keyText: String? {
        if case .key(let text) = self { return text }
        return nil
    }

    var mediaName: String? {
        if case .media(let name) = self { return name }
        return nil
    }

    func compile(keyMap: KeyMap) throws -> KeyRule.Target {
        switch self {
        case .key(let text): return .key(try Shortcut(text, keyMap: keyMap))
        case .media(let name):
            guard let code = MediaKey.codes[name] else { throw RuleError("未知媒体键「\(name)」。") }
            return .media(code)
        }
    }
}

enum ConfigurationFile {
    static func read(_ url: URL) throws -> String? {
        try allowingMissing(url) {
            try requestDownloadIfNeeded(url)
            var coordinationError: NSError?
            var result: Result<String, Error>?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { file in
                result = Result { try readAvailableFile(file) }
            }
            if let coordinationError { throw coordinationError }
            guard let result else { throw RuleError("暂时无法读取 \(url.lastPathComponent)。") }
            return try result.get()
        }
    }

    static func readForWrite(_ url: URL) throws -> String? {
        try allowingMissing(url) {
            try requestDownloadIfNeeded(url)
            return try readAvailableFile(url)
        }
    }

    static func coordinateWrite<T>(to url: URL, options: NSFileCoordinator.WritingOptions, work: (URL) throws -> T) throws -> T {
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &coordinationError) { file in
            result = Result { try work(file) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw RuleError("暂时无法保存 \(url.lastPathComponent)。") }
        return try result.get()
    }

    static func write(_ text: String, to url: URL, replacing original: String?) throws {
        guard try readForWrite(url) == original else { throw ConfigurationFileIssue.changed }
        let data = Data(text.utf8)
        if original != nil {
            try data.write(to: url, options: .atomic)
            return
        }

        // Publish a complete file atomically without replacing one just created by another writer.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".keyremap-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        if renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            if code == EEXIST { throw ConfigurationFileIssue.changed }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: url.path])
        }
    }

    private static func allowingMissing(_ url: URL, read: () throws -> String) throws -> String? {
        do {
            return try read()
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            if names.contains(".\(url.lastPathComponent).icloud") {
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                throw ConfigurationFileIssue.downloading(url.lastPathComponent)
            }
            if names.contains(url.lastPathComponent) { throw ConfigurationFileIssue.changed }
            return nil
        }
    }

    private static func requestDownloadIfNeeded(_ url: URL) throws {
        let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        if values?.isUbiquitousItem == true, values?.ubiquitousItemDownloadingStatus == .notDownloaded {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            throw ConfigurationFileIssue.downloading(url.lastPathComponent)
        }
    }

    private static func readAvailableFile(_ url: URL) throws -> String {
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            throw RuleError("macOS 没有允许读取 \(url.lastPathComponent)。请重新选择规则文件夹。")
        }
    }
}
