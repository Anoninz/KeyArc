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

    static let repository = URL(string: "https://github.com/Anoninz/KeyArc")!
    static let releases = repository.appendingPathComponent("releases/latest")

    private static func assetName(for version: String) -> String {
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        return "KeyArc-\(version)-macOS27-\(architecture).dmg"
    }

    var url: URL {
        URL.cachesDirectory
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "local.keyarc.KeyArc", isDirectory: true)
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

    private static func newerRelease(than current: String, session: URLSession) async throws -> (Release, String)? {
        let endpoint = URL(string: "https://api.github.com/repos/Anoninz/KeyArc/releases/latest")!
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("KeyArc/\(current)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let release = try decoder.decode(Release.self, from: data)
        let version = release.tagName.hasPrefix("v") ? String(release.tagName.dropFirst()) : release.tagName
        guard isNewer(version, than: current) else { return nil }
        return (release, version)
    }

    // Preview builds only query the tag and leave the installed release cache alone.
    static func newerVersion(than current: String) async throws -> String? {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        return try await newerRelease(than: current, session: session)?.1
    }

    static func downloadNewer(than current: String) async throws -> UpdatePackage? {
        guard let (release, version) = try await newerRelease(than: current, session: .shared) else { return nil }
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
