import Foundation

/// One file or folder of an app's data container, as `devicectl device info files` lists it.
public struct ContainerEntry: Equatable, Sendable {
    public let relativePath: String
    public let isDirectory: Bool
    public let size: Int?
    public let modified: Date?

    public init(relativePath: String, isDirectory: Bool, size: Int?, modified: Date?) {
        self.relativePath = relativePath
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
    }
}

/// Reads and writes an app's data container on a device with `devicectl` (domain
/// `appDataContainer`). File contents are never logged.
public struct AppDataContainer: Sendable {
    private let runner: CommandRunning
    private let scratchRoot: URL
    /// How long to wait before retrying a copy that failed: a `devicectl copy` is interrupted when the
    /// app is force-quit mid-transfer, and the pause lets the device settle (the app finishes dying)
    /// before the retry, which reads the now-stable container. Tests pass `.zero`.
    private let copyRetryDelay: Duration

    /// Left out of a backup, always: the app's temporary files, and iOS's dyld closure cache (rebuilt by
    /// the system, never the person's data, and written read-only, which broke a copy retry into a
    /// destination already holding it: « Permission denied »).
    static let excludedPrefixes = ["tmp/", "Library/Caches/com.apple.dyld/"]
    static let cachesPrefix = "Library/Caches/"
    /// A copy is tried this many times total before giving up (one try plus retries).
    static let copyAttempts = 3

    public init(runner: CommandRunning, scratchRoot: URL = FileManager.default.temporaryDirectory,
                copyRetryDelay: Duration = .seconds(2)) {
        self.runner = runner
        self.scratchRoot = scratchRoot
        self.copyRetryDelay = copyRetryDelay
    }

    /// The container's entries; nil when the listing isn't available or readable (the signal to
    /// fall back to a full copy). Throws only on cancellation or a runner failure.
    public func listFiles(signedBundleID: String, deviceID: String) async throws -> [ContainerEntry]? {
        let listFile = scratchRoot.appendingPathComponent("xside-container-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: listFile) }
        let result = try await runner.run("/usr/bin/xcrun",
                                          ["devicectl", "device", "info", "files", "--device", deviceID,
                                           "--domain-type", "appDataContainer", "--domain-identifier", signedBundleID,
                                           "--json-output", listFile.path],
                                          cwd: nil, timeout: CommandTimeout.deviceQuery)
        guard result.status == 0, let data = try? Data(contentsOf: listFile) else { return nil }
        return Self.parse(data)
    }

    static func parse(_ json: Data) -> [ContainerEntry]? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let files = result["files"] as? [Any] else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        return files.compactMap { item in
            guard let f = item as? [String: Any], let path = f["relativePath"] as? String,
                  Self.isSafeRelativePath(path) else { return nil }
            let isDirectory = (f["resources"] as? [String: Any])?["isDirectory"] as? Bool == true
            let metadata = f["metadata"] as? [String: Any] ?? [:]
            let dateText = metadata["lastModDate"] as? String
            return ContainerEntry(relativePath: path, isDirectory: isDirectory,
                                  size: (metadata["size"] as? NSNumber).map { $0.intValue },
                                  modified: dateText.flatMap { iso.date(from: $0) ?? plain.date(from: $0) })
        }
    }

    /// Copies `relativePath` of the container to `dest` on the Mac.
    /// `root`: the backup's own folder that `dest` lies in. A retry empties `dest` first, and only ever
    /// inside `root`; without one, a retry just runs again over what's there.
    public func pull(signedBundleID: String, deviceID: String, relativePath: String, to dest: URL,
                     within root: URL? = nil) async throws {
        if let root, !Self.isInside(dest, root) {
            throw XSideError.invalidIPA("Backup destination outside its folder: \(dest.lastPathComponent)")
        }
        try await copy(["devicectl", "device", "copy", "from", "--device", deviceID,
                        "--domain-type", "appDataContainer", "--domain-identifier", signedBundleID,
                        "--source", relativePath, "--destination", dest.path],
                       beforeRetry: { try Self.resetDestination(dest, within: root) })
    }

    /// A container path from the device's listing that stays inside the backup's folder: relative,
    /// and no `.`, `..` or empty component (one trailing `/` is allowed). The listing is the device's
    /// word, so nothing in it is trusted to stay put.
    /// Checked on the UTF-8 bytes the file system sees, not on Swift Characters: a `/` carrying a
    /// combining mark is a single Character, yet byte 0x2F on disk.
    static func isSafeRelativePath(_ path: String) -> Bool {
        var bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.first != 0x2F, !bytes.contains(0) else { return false }
        if bytes.last == 0x2F { bytes.removeLast() }
        let parts = bytes.split(separator: 0x2F, omittingEmptySubsequences: false)
        return !parts.isEmpty && !parts.contains {
            $0.isEmpty || $0.elementsEqual([0x2E]) || $0.elementsEqual([0x2E, 0x2E])
        }
    }

    /// `url` is `root` or lies under it (`.`/`..` resolved), and no component below `root` is a symbolic
    /// link, dangling or not, checked without following it (lstat): an earlier copy can leave a link in
    /// the backup folder, and writing through it would leave the folder. Components that don't exist
    /// yet (a file about to be pulled) end the check: nothing is there to be a link.
    static func isInside(_ url: URL, _ root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path == rootPath || path.hasPrefix(rootPath + "/") else { return false }
        let fm = FileManager.default
        var current = URL(fileURLWithPath: rootPath, isDirectory: true)
        for component in path.dropFirst(rootPath.count).split(separator: "/") {
            current.appendPathComponent(String(component))
            guard let attributes = try? fm.attributesOfItem(atPath: current.path) else { return true }
            if attributes[.type] as? FileAttributeType == .typeSymbolicLink { return false }
        }
        return true
    }

    /// Empties a pull's destination before a retry: what the interrupted attempt left there (some of it
    /// read-only) must not make the next one fail with « Permission denied ». A directory is recreated
    /// empty, since devicectl copies into an existing one; a file is just removed. Refused (nothing
    /// deleted) unless `dest`, symlinks resolved, is `root` or inside it.
    static func resetDestination(_ dest: URL, within root: URL?) throws {
        guard let root, isInside(dest, root) else { return }
        let fm = FileManager.default
        // The item itself, not what a link points at.
        guard let type = (try? fm.attributesOfItem(atPath: dest.path))?[.type] as? FileAttributeType else { return }
        let isDirectory = type == .typeDirectory
        if isDirectory { makeDirectoriesWritable(dest) }
        try fm.removeItem(at: dest)
        if isDirectory { try fm.createDirectory(at: dest, withIntermediateDirectories: true) }
    }

    /// Adds the owner's write bit to every real directory of a tree (all that removing its entries
    /// needs), never through a symbolic link: a link in it can't make this touch anything outside.
    private static func makeDirectoriesWritable(_ url: URL) {
        let fm = FileManager.default
        let inside = (fm.enumerator(atPath: url.path)?.allObjects as? [String] ?? []).map { url.appendingPathComponent($0).path }
        for path in [url.path] + inside {
            guard let attributes = try? fm.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeDirectory,
                  let mode = attributes[.posixPermissions] as? NSNumber else { continue }
            _ = fchmodat(AT_FDCWD, path, mode_t(mode.intValue | 0o200), AT_SYMLINK_NOFOLLOW)
        }
    }

    /// Copies `src` from the Mac to `relativePath` of the container.
    public func push(signedBundleID: String, deviceID: String, from src: URL, relativePath: String) async throws {
        try await copy(["devicectl", "device", "copy", "to", "--device", deviceID,
                        "--domain-type", "appDataContainer", "--domain-identifier", signedBundleID,
                        "--source", src.path, "--destination", relativePath])
    }

    /// Stops the app (`executable` is its main executable's name). The device's process list is
    /// read first: an app that isn't in it isn't running, nothing to stop. A list that can't be
    /// read throws.
    public func terminate(executable: String, deviceID: String) async throws {
        let file = scratchRoot.appendingPathComponent("xside-processes-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let listed = try await runner.run("/usr/bin/xcrun",
                                          ["devicectl", "device", "info", "processes", "--device", deviceID,
                                           "--json-output", file.path],
                                          cwd: nil, timeout: CommandTimeout.deviceQuery)
        try Self.check(listed)
        guard let data = try? Data(contentsOf: file),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let processes = (root["result"] as? [String: Any])?["runningProcesses"] as? [Any] else {
            throw XSideError.commandFailed(tool: "devicectl", status: listed.status)
        }
        let pid = processes.compactMap { item -> Int? in
            guard let p = item as? [String: Any], let text = p["executable"] as? String,
                  let url = URL(string: text) ?? URL(string: text.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""),
                  url.path.contains("/Bundle/Application/"), url.lastPathComponent == executable,
                  url.deletingLastPathComponent().pathExtension == "app" else { return nil }
            return (p["processIdentifier"] as? NSNumber)?.intValue
        }.first
        guard let pid else { return }
        let result = try await runner.run("/usr/bin/xcrun",
                                          ["devicectl", "device", "process", "terminate", "--device", deviceID, "--pid", String(pid)],
                                          cwd: nil, timeout: CommandTimeout.deviceQuery)
        try Self.check(result)
    }

    private static func check(_ result: CommandResult) throws {
        guard result.status == 0 else {
            let mapped = Installer.mapError(String(decoding: result.stdout, as: UTF8.self) + "\n" + result.stderr)
            if case .commandFailed = mapped { throw XSideError.commandFailed(tool: "devicectl", status: result.status) }
            throw mapped
        }
    }

    /// Runs a `devicectl copy`, retrying a failed one a few times (force-quitting the app mid-backup
    /// interrupts the running copy, but the container is still readable once the app is dead, so the
    /// retry finishes — killing the app must not cut the operation). A cancelled copy is never
    /// retried. `beforeRetry` runs before each retry: a pull empties its destination there, since
    /// devicectl cannot overwrite a read-only file the interrupted attempt left behind.
    private func copy(_ arguments: [String], beforeRetry: (() throws -> Void)? = nil) async throws {
        var lastError: Error = XSideError.commandFailed(tool: "devicectl", status: 1)
        for attempt in 0..<Self.copyAttempts {
            if attempt > 0 {
                try Task.checkCancellation() // a cancelled backup/restore doesn't retry
                if copyRetryDelay > .zero { try? await Task.sleep(for: copyRetryDelay) }
                try Task.checkCancellation()
                try beforeRetry?()
            }
            do {
                let result = try await runner.run("/usr/bin/xcrun", arguments, cwd: nil, timeout: CommandTimeout.deviceInstall)
                guard result.status == 0 else {
                    let mapped = Installer.mapError(String(decoding: result.stdout, as: UTF8.self) + "\n" + result.stderr)
                    if case .commandFailed = mapped { throw XSideError.commandFailed(tool: "devicectl", status: result.status) }
                    throw mapped
                }
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError
    }
}
