import Foundation

/// Naming for the copies XSide keeps of the `.ipa` files it downloads, when the person turned that on
/// (Réglages > Fichiers téléchargés). Pure, so it is unit tested; the copy itself lives in `AppModel`.
public enum DownloadKeep {
    /// A file name for a kept download: "<app>_<version>.<ext>", the app name and tag sanitized to a
    /// safe, single-line name. When the app name is blank, the asset name is used but still reduced to
    /// a safe last-path component (asset names come from the release and are never trusted).
    public static func fileName(appName: String?, tag: String, assetName: String) -> String {
        let app = sanitize(appName ?? "")
        guard !app.isEmpty else { return safeName(assetName) }
        let version = sanitize(UpdateChecker.displayTag(tag))
        let ext = sanitize((assetName as NSString).pathExtension)
        let base = version.isEmpty ? app : "\(app)_\(version)"
        return ext.isEmpty ? base : "\(base).\(ext)"
    }

    /// A single, safe file name from an untrusted proposal (e.g. a release asset name): its last path
    /// component only, path separators and control characters stripped, and `.`/`..`/empty mapped to
    /// `fallback`. Never contains a `/` or `\`, so appending it to a folder cannot escape that folder.
    public static func safeName(_ proposed: String, fallback: String = "download.ipa") -> String {
        let cleaned = sanitize((proposed as NSString).lastPathComponent)
        return (cleaned.isEmpty || cleaned == "." || cleaned == "..") ? fallback : cleaned
    }

    /// `name` made unique against `existing` by inserting " (2)", " (3)"… before the extension.
    public static func disambiguate(_ name: String, existing: Set<String>) -> String {
        guard existing.contains(name) else { return name }
        let ns = name as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            if !existing.contains(candidate) { return candidate }
            n += 1
        }
    }

    /// « Remplacer la version précédente »: the earlier copy to delete once `kept` is written, or nil.
    /// Only the file XSide itself kept last for this app (`tracked`, its full path), never the one just
    /// written, and only when it sits directly in the folder chosen now: a copy left in an earlier folder
    /// is the person's, and nothing is ever matched by name (a file of theirs could look the same).
    public static func previousToRemove(tracked: String?, kept: String, folder: String, replace: Bool) -> String? {
        guard replace, let tracked else { return nil }
        let old = URL(fileURLWithPath: tracked).standardizedFileURL
        let new = URL(fileURLWithPath: kept).standardizedFileURL
        guard old.path != new.path else { return nil }
        let dir = URL(fileURLWithPath: folder).standardizedFileURL
        guard old.deletingLastPathComponent().path == dir.path else { return nil }
        return old.path
    }

    /// A copy XSide kept, by identity: its path, and the regular file found there when it was written
    /// (inode and size). « Replace the previous one » removes it only while that very file is there.
    public struct KeptFile: Codable, Equatable, Sendable {
        public let path: String
        public let inode: UInt64
        public let size: Int64

        /// The regular file at `path` now (a link, a folder or nothing: nil).
        public init?(identifying path: String) {
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            self.path = path
            inode = UInt64(info.st_ino)
            size = Int64(info.st_size)
        }

        /// The same file is still at `path`: not replaced, not turned into a folder or a link.
        public func isStillThere() -> Bool {
            KeptFile(identifying: path) == self
        }
    }

    /// Replaces path-unsafe and control characters with a space, collapses runs of spaces, and trims.
    private static func sanitize(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.newlines).union(.controlCharacters)
        let mapped = String(s.unicodeScalars.map { bad.contains($0) ? " " : Character($0) })
        let collapsed = mapped.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return collapsed.trimmingCharacters(in: .whitespaces)
    }
}
