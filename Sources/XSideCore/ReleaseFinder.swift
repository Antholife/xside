import Foundation

/// An installable file (`.ipa` or `.deb`) of a GitHub release, its URL already validated.
public struct ReleaseAsset: Equatable, Sendable {
    public let name: String
    public let url: URL
    public let size: Int

    public init(name: String, url: URL, size: Int) {
        self.name = name
        self.url = url
        self.size = size
    }
}

/// The release an update installs, handed to the signing so the device's baseline and the phone's
/// Status show it the moment the app is signed (not the previous release until `markInstalled` runs).
public struct InstalledRelease: Codable, Equatable, Sendable {
    public let tag: String
    public let name: String?
    public let trigger: String?
    /// The app version the release's IPA holds: the release is stamped only on a signing of that
    /// version (the stored IPA may have been replaced meanwhile). nil: not checked.
    public let expectedVersion: String?

    public init(tag: String, name: String?, trigger: String?, expectedVersion: String? = nil) {
        self.tag = tag; self.name = name; self.trigger = trigger; self.expectedVersion = expectedVersion
    }

    public init(_ found: FoundRelease, expectedVersion: String? = nil) {
        self.init(tag: found.tag, name: found.name, trigger: found.trigger, expectedVersion: expectedVersion)
    }

    /// True when a signing of `version` installs this release.
    public func matches(version: String?) -> Bool {
        expectedVersion == nil || UpdateApply.applied(storedVersion: version, expected: expectedVersion)
    }
}

public struct FoundRelease: Equatable, Sendable {
    public let tag: String
    public let isPrerelease: Bool
    public let asset: ReleaseAsset
    /// `<tag>|<asset name>|<updated_at>`: changes when the release or its file is replaced.
    public let trigger: String
    /// The GitHub release's title (its `name`, e.g. « YTKACE v1.1.8 »), nil when the release has none.
    public let name: String?

    public init(tag: String, isPrerelease: Bool, asset: ReleaseAsset, trigger: String, name: String? = nil) {
        self.tag = tag
        self.isPrerelease = isPrerelease
        self.asset = asset
        self.trigger = trigger
        self.name = name
    }
}

public enum ReleaseKind: Sendable { case ipa, deb }

public enum ReleaseFind: Equatable, Sendable {
    case found(FoundRelease)
    case ambiguous(assets: [ReleaseAsset])
    case none
}

/// Reads a repo's GitHub releases JSON and finds the `.ipa`/`.deb` to follow. A sibling of
/// `AuthorReleaseClient.choose` (which picks a dependency's `.deb`); asset URLs go through the
/// same validator.
public enum ReleaseFinder {
    private typealias Entry = (tag: String, isPrerelease: Bool, asset: ReleaseAsset, updatedAt: String, name: String?)

    public static func installableAssets(_ listJSON: Data, source: GitHubSource, kind: ReleaseKind) throws
        -> [(tag: String, isPrerelease: Bool, asset: ReleaseAsset, name: String?)] {
        entries(listJSON, source: source, kind: kind).map { ($0.tag, $0.isPrerelease, $0.asset, $0.name) }
    }

    public static func choose(_ listJSON: Data, source: GitHubSource, kind: ReleaseKind,
                              variant: VariantSelector) throws -> ReleaseFind {
        let all = entries(listJSON, source: source, kind: kind)
        // Release by release, newest first: the first release with a matching asset is the one.
        var order: [String] = []
        for e in all where !order.contains(e.tag) { order.append(e.tag) }
        for tag in order {
            let matching = all.filter { $0.tag == tag && variant.matches($0.asset.name) }
            switch matching.count {
            case 0: continue
            case 1:
                let e = matching[0]
                return .found(FoundRelease(tag: e.tag, isPrerelease: e.isPrerelease, asset: e.asset,
                                           trigger: "\(e.tag)|\(e.asset.name)|\(e.updatedAt)", name: e.name))
            default: return .ambiguous(assets: matching.map(\.asset))
            }
        }
        return .none
    }

    private static func entries(_ data: Data, source: GitHubSource, kind: ReleaseKind) -> [Entry] {
        let suffix = kind == .ipa ? ".ipa" : ".deb"
        let releases = (try? JSONSerialization.jsonObject(with: data)) as? [Any] ?? []
        var out: [Entry] = []
        for case let release as [String: Any] in releases.prefix(AuthorReleases.maxReleases) {
            if release["draft"] as? Bool == true { continue }
            guard let tag = release["tag_name"] as? String, !tag.isEmpty else { continue }
            let pre = release["prerelease"] as? Bool == true
            let releaseName = (release["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } // the release title, when set
            for case let asset as [String: Any] in (release["assets"] as? [Any] ?? []).prefix(AuthorReleases.maxAssets) {
                guard let name = asset["name"] as? String, name.utf8.count <= 256,
                      name.lowercased().hasSuffix(suffix),
                      let size = (asset["size"] as? NSNumber).flatMap({ Int(exactly: $0.doubleValue) }), size > 0, size <= kind.maxBytes,
                      let link = asset["browser_download_url"] as? String,
                      let url = AuthorReleaseClient.assetURL(link, of: source) else { continue }
                let updated = asset["updated_at"] as? String ?? ""
                out.append((tag, pre, ReleaseAsset(name: name, url: url, size: size), updated, releaseName))
            }
        }
        return out
    }
}

/// Fixed download caps: the size a release lists is attacker-controlled, so it never sets the limit.
public enum AppUpdateLimits {
    public static let maxIPABytes = 600 * 1024 * 1024
}

extension ReleaseKind {
    public var maxBytes: Int { self == .ipa ? AppUpdateLimits.maxIPABytes : DebLimits.maxDebBytes }
}


extension ReleaseFinder {
    /// Fetches the repo's releases list (api.github.com only, size-capped) and returns its
    /// installable assets of `kind`, newest first. Throws when the list can't be fetched or read.
    public static func fetchInstallableAssets(source: GitHubSource, kind: ReleaseKind, fetcher: HTTPFetching,
                                              workDir: URL) async throws
        -> [(tag: String, isPrerelease: Bool, asset: ReleaseAsset, name: String?)] {
        let fm = FileManager.default
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        let file = workDir.appendingPathComponent("releases-\(UUID().uuidString).json")
        defer { try? fm.removeItem(at: file) }
        _ = try await fetcher.fetch(source.api, maxBytes: AuthorReleases.maxListBytes, to: file,
                                    stayingOn: AuthorReleases.apiOrigin)
        return try installableAssets(try Data(contentsOf: file), source: source, kind: kind)
    }
}
