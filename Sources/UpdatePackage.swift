import CryptoKit
import Foundation

struct UpdatePackage {
    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let digest: String?
        }
        let tagName: String
        let assets: [Asset]
    }

    let version: String
    let digest: String

    private static let repository = URL(string: "https://github.com/Anoninz/KeyRemap")!
    static let releases = repository.appendingPathComponent("releases/latest")

    private static func assetName(for version: String) -> String {
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        return "KeyRemap-\(version)-macOS27-\(architecture).dmg"
    }

    var url: URL {
        URL.cachesDirectory
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "local.keyremap.KeyRemap", isDirectory: true)
            .appendingPathComponent("Updates", isDirectory: true)
            .appendingPathComponent(Self.assetName(for: version))
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let parts = candidate.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts.allSatisfy { UInt($0) != nil }
            && candidate.compare(current, options: .numeric) == .orderedDescending
    }

    func isValid(at location: URL) -> Bool {
        guard let data = try? Data(contentsOf: location, options: .mappedIfSafe) else { return false }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return digest == "sha256:" + hash
    }

    static func downloadNewer(than current: String) async throws -> UpdatePackage? {
        let endpoint = URL(string: "https://api.github.com/repos/Anoninz/KeyRemap/releases/latest")!
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("KeyRemap/\(current)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let release = try decoder.decode(Release.self, from: data)
        let version = release.tagName.hasPrefix("v") ? String(release.tagName.dropFirst()) : release.tagName
        guard isNewer(version, than: current) else { return nil }
        let name = assetName(for: version)
        guard let digest = release.assets.first(where: { $0.name == name })?.digest else {
            throw URLError(.resourceUnavailable)
        }
        let package = UpdatePackage(version: version, digest: digest)
        guard !package.isValid(at: package.url) else { return package }

        let downloadURL = repository.appendingPathComponent("releases/download")
            .appendingPathComponent(release.tagName).appendingPathComponent(name)
        let (temporary, downloadResponse) = try await URLSession.shared.download(from: downloadURL)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard (downloadResponse as? HTTPURLResponse)?.statusCode == 200,
              package.isValid(at: temporary) else { throw URLError(.cannotDecodeContentData) }

        let files = FileManager.default
        try files.createDirectory(at: package.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if files.fileExists(atPath: package.url.path) {
            _ = try files.replaceItemAt(package.url, withItemAt: temporary, options: .usingNewMetadataOnly)
        } else {
            try files.moveItem(at: temporary, to: package.url)
        }
        return package
    }
}
