import Testing
import Foundation
@testable import XSideCore

/// Plays devicectl for the app's data container: the listing writes `--json-output`.
private final class ContainerRunner: CommandRunning, @unchecked Sendable {
    var listing: Data?
    var result = CommandResult(status: 0, stdout: Data(), stderr: "")
    var processesResult = CommandResult(status: 0, stdout: Data(), stderr: "")
    var processes = Data()
    /// The first N `copy` calls fail (status 1), as when the app is force-quit mid-transfer; the rest
    /// succeed. The copy is retried, so a transient interruption still finishes.
    var copyFailuresRemaining = 0
    private let lock = NSLock()
    private(set) var calls: [[String]] = []

    func run(_ executable: String, _ arguments: [String], cwd: URL?, timeout: Duration) async throws -> CommandResult {
        lock.withLock { calls.append(arguments) }
        if arguments.starts(with: ["devicectl", "device", "info", "files"]) {
            guard result.status == 0 else { return result }
            if let listing, let i = arguments.firstIndex(of: "--json-output") {
                try listing.write(to: URL(fileURLWithPath: arguments[i + 1]))
            }
            return result
        }
        if arguments.starts(with: ["devicectl", "device", "info", "processes"]) {
            guard processesResult.status == 0 else { return processesResult }
            if let i = arguments.firstIndex(of: "--json-output") {
                try processes.write(to: URL(fileURLWithPath: arguments[i + 1]))
            }
            return processesResult
        }
        if arguments.starts(with: ["devicectl", "device", "copy"]) {
            let fail = lock.withLock { () -> Bool in
                if copyFailuresRemaining > 0 { copyFailuresRemaining -= 1; return true }
                return false
            }
            if fail { return CommandResult(status: 1, stdout: Data(), stderr: "ERROR: copy interrupted") }
        }
        return result
    }
}

/// First copy: turns the destination (or, with `linkParent`, its parent) into a link to `outside`, then
/// fails. Every later copy writes a marker into the destination, as devicectl would.
private final class LinkingRunner: CommandRunning, @unchecked Sendable {
    let outside: URL
    let linkParent: Bool
    var attempts = 0
    init(outside: URL, linkParent: Bool) { self.outside = outside; self.linkParent = linkParent }

    func run(_ executable: String, _ arguments: [String], cwd: URL?, timeout: Duration) async throws -> CommandResult {
        guard arguments.starts(with: ["devicectl", "device", "copy", "from"]),
              let i = arguments.firstIndex(of: "--destination") else { return CommandResult(status: 0, stdout: Data(), stderr: "") }
        let dest = URL(fileURLWithPath: arguments[i + 1])
        attempts += 1
        let fm = FileManager.default
        if attempts == 1 {
            let target = linkParent ? dest.deletingLastPathComponent() : dest
            try fm.removeItem(at: target)
            try fm.createSymbolicLink(at: target, withDestinationURL: outside)
            return CommandResult(status: 1, stdout: Data(), stderr: "ERROR: interrupted")
        }
        try Data("m".utf8).write(to: dest.appendingPathComponent("marker"))
        return CommandResult(status: 0, stdout: Data(), stderr: "")
    }
}

/// First copy: leaves a read-only file in the destination (as an interrupted devicectl copy did with
/// iOS's dyld cache), then fails. Second copy: records what it finds there, then succeeds.
private final class LeftoverRunner: CommandRunning, @unchecked Sendable {
    var attempts = 0
    var sawLeftover: Bool?
    var destExisted: Bool?

    func run(_ executable: String, _ arguments: [String], cwd: URL?, timeout: Duration) async throws -> CommandResult {
        guard arguments.starts(with: ["devicectl", "device", "copy", "from"]),
              let i = arguments.firstIndex(of: "--destination") else { return CommandResult(status: 0, stdout: Data(), stderr: "") }
        let dest = URL(fileURLWithPath: arguments[i + 1])
        let leftover = dest.appendingPathComponent("Caches/YouTube.dyld4")
        attempts += 1
        if attempts == 1 {
            try FileManager.default.createDirectory(at: leftover.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: leftover)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: leftover.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: leftover.deletingLastPathComponent().path)
            return CommandResult(status: 1, stdout: Data(), stderr: "ERROR: interrupted")
        }
        sawLeftover = FileManager.default.fileExists(atPath: leftover.path)
        destExisted = FileManager.default.fileExists(atPath: dest.path)
        return CommandResult(status: 0, stdout: Data(), stderr: "")
    }
}

@Suite struct AppDataContainerTests {
    /// A retried pull starts from an empty destination: what the interrupted attempt left there (some
    /// of it read-only) made every retry fail with « Permission denied » (YouTube, 2026-12-14). The
    /// directory itself is kept: devicectl copies into an existing one.
    /// The listing comes from the device: a path that could leave the backup's folder (absolute, `..`,
    /// `.`, empty components) is dropped, so no copy or cleanup is ever aimed outside it.
    /// Fail closed: an unsafe path is not dropped (a folder copied whole would still bring it along,
    /// unchecked), it refuses the whole listing. Only the container root itself ("" or ".") is skipped.
    @Test func listFiles_refusesAListingWithAnUnsafePath() async throws {
        for bad in ["../x", "/etc/y", "a/../b", "./c", "a//d", "link/\u{301}x"] {
            let runner = ContainerRunner()
            let paths = ["Documents/a", bad, "Library/ok"]
            let files: [[String: Any]] = paths.map { ["relativePath": $0, "resources": ["isDirectory": false], "metadata": [:]] }
            runner.listing = try JSONSerialization.data(withJSONObject: ["result": ["files": files]])
            await #expect(throws: XSideError.unsafeBackupPaths) {
                _ = try await container(runner).listFiles(signedBundleID: "b", deviceID: "D1")
            }
        }
    }

    /// An entry that can't be read (no `relativePath`) refuses the listing too: it could be anything a
    /// folder copied whole brings along.
    @Test func listFiles_refusesAnUnreadableEntry() async throws {
        let runner = ContainerRunner()
        let files: [Any] = [["relativePath": "Documents/a", "resources": ["isDirectory": false], "metadata": [:]],
                            ["resources": ["isDirectory": false], "metadata": [:]],
                            "not an entry"]
        for bad in files.dropFirst() {
            runner.listing = try JSONSerialization.data(withJSONObject: ["result": ["files": [files[0], bad]]])
            await #expect(throws: XSideError.unsafeBackupPaths) {
                _ = try await container(runner).listFiles(signedBundleID: "b", deviceID: "D1")
            }
        }
    }

    @Test func listFiles_skipsTheContainerRootEntry() async throws {
        let runner = ContainerRunner()
        let files: [[String: Any]] = ["", ".", "Documents/a"].map {
            ["relativePath": $0, "resources": ["isDirectory": $0 != "Documents/a"], "metadata": [:]]
        }
        runner.listing = try JSONSerialization.data(withJSONObject: ["result": ["files": files]])
        let entries = try #require(try await container(runner).listFiles(signedBundleID: "b", deviceID: "D1"))
        #expect(entries.map(\.relativePath) == ["Documents/a"])
    }

    /// Checked on the bytes the file system sees, not on Swift characters: a `/` carrying a combining
    /// mark is one Character (so it splits nothing and doesn't start the path), yet byte 0x2F on disk.
    @Test func isSafeRelativePath_checksBytesNotCharacters() {
        #expect(!AppDataContainer.isSafeRelativePath("..\u{2F}\u{301}etc"))   // « ../́etc »: a .. component on disk
        #expect(!AppDataContainer.isSafeRelativePath("\u{2F}\u{301}etc"))     // starts with byte 0x2F
        #expect(!AppDataContainer.isSafeRelativePath("a/b\u{0}c"))            // NUL
        #expect(AppDataContainer.isSafeRelativePath("Documents/caf\u{E9}.db"))
        #expect(AppDataContainer.isSafeRelativePath("Library/"))
    }

    /// A pull aimed outside its backup folder is refused before anything is copied.
    @Test func pull_refusesADestinationOutsideTheRoot() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("xs-pullroot-\(UUID().uuidString)")
        let root = base.appendingPathComponent("backup")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let runner = ContainerRunner()
        await #expect(throws: XSideError.self) {
            try await container(runner).pull(signedBundleID: "b", deviceID: "D1", relativePath: "x",
                                             to: root.appendingPathComponent("../elsewhere"), within: root)
        }
        #expect(runner.calls.isEmpty)
    }

    /// No component under the backup folder may be a symbolic link, dangling or not: an earlier copy
    /// can leave one there (case folding helps a later path land on it), and devicectl would write
    /// through it, out of the folder.
    @Test func pull_refusesAPathThroughASymlink() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("xs-pulllink-\(UUID().uuidString)")
        let root = base.appendingPathComponent("backup"), outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        // A dangling link as the last component.
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("dangling"),
                                                   withDestinationURL: base.appendingPathComponent("nowhere"))
        // A link to a real folder outside, as an ancestor.
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Documents"), withDestinationURL: outside)
        let runner = ContainerRunner()
        await #expect(throws: XSideError.self) {
            try await container(runner).pull(signedBundleID: "b", deviceID: "D1", relativePath: "x",
                                             to: root.appendingPathComponent("dangling"), within: root)
        }
        await #expect(throws: XSideError.self) {
            try await container(runner).pull(signedBundleID: "b", deviceID: "D1", relativePath: "x",
                                             to: root.appendingPathComponent("Documents/a.db"), within: root)
        }
        #expect(runner.calls.isEmpty)
    }

    /// The link check splits on bytes too: « link/́x » is one Character component but two on disk, the
    /// first being a link.
    @Test func pull_refusesALinkHiddenBehindACombiningSlash() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("xs-combo-\(UUID().uuidString)")
        let root = base.appendingPathComponent("backup"), outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        let runner = ContainerRunner()
        await #expect(throws: XSideError.self) {
            try await container(runner).pull(signedBundleID: "b", deviceID: "D1", relativePath: "x",
                                             to: URL(fileURLWithPath: root.path + "/link/\u{301}x"), within: root)
        }
        #expect(runner.calls.isEmpty)
        // And such a path never comes out of the device's listing.
        #expect(!AppDataContainer.isSafeRelativePath("link/\u{301}x"))
    }

    /// A first attempt that left a link where the destination was: the retry removes the link itself
    /// (never following it), recreates the folder, and copies there, never through the link.
    @Test func pull_retryNeverWritesThroughALinkAtTheDestination() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("xs-retrylink-\(UUID().uuidString)")
        let root = base.appendingPathComponent("backup"), outside = base.appendingPathComponent("outside")
        let dest = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let runner = LinkingRunner(outside: outside, linkParent: false)
        try await AppDataContainer(runner: runner, copyRetryDelay: .zero)
            .pull(signedBundleID: "b", deviceID: "D1", relativePath: "Library", to: dest, within: root)
        #expect(runner.attempts == 2)
        #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("marker").path))
        #expect(FileManager.default.fileExists(atPath: dest.appendingPathComponent("marker").path))
        let type = try FileManager.default.attributesOfItem(atPath: dest.path)[.type] as? FileAttributeType
        #expect(type == .typeDirectory)
    }

    /// A link above the destination after a failed attempt: the retry is refused (fail closed), not run.
    @Test func pull_retryIsRefusedWhenAParentBecameALink() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("xs-retryparent-\(UUID().uuidString)")
        let root = base.appendingPathComponent("backup"), outside = base.appendingPathComponent("outside")
        let dest = root.appendingPathComponent("Library/Sub")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("Sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let runner = LinkingRunner(outside: outside, linkParent: true)
        await #expect(throws: XSideError.self) {
            try await AppDataContainer(runner: runner, copyRetryDelay: .zero)
                .pull(signedBundleID: "b", deviceID: "D1", relativePath: "Library/Sub", to: dest, within: root)
        }
        #expect(runner.attempts == 1)
        #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("Sub/marker").path))
    }

    /// A pull never lands in a folder another pull already filled: whatever is there (a link among it)
    /// would be written through.
    @Test func pull_refusesANonEmptyDestination() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("xs-full-\(UUID().uuidString)")
        let root = base.appendingPathComponent("backup"), dest = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: dest.appendingPathComponent("earlier"))
        defer { try? FileManager.default.removeItem(at: base) }
        let runner = ContainerRunner()
        await #expect(throws: XSideError.self) {
            try await container(runner).pull(signedBundleID: "b", deviceID: "D1", relativePath: "Library", to: dest, within: root)
        }
        #expect(runner.calls.isEmpty)
    }

    /// A retry's cleanup only ever deletes inside the backup's own folder.
    @Test func resetDestination_refusesOutsideTheRoot() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("xs-reset-\(UUID().uuidString)")
        let root = base.appendingPathComponent("backup"), outside = base.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outside.appendingPathComponent("f"))
        defer { try? FileManager.default.removeItem(at: base) }
        // Refused loudly (fail closed), and nothing deleted.
        #expect(throws: XSideError.self) { try AppDataContainer.resetDestination(outside, within: root) }
        #expect(throws: XSideError.self) {
            try AppDataContainer.resetDestination(root.appendingPathComponent("../other"), within: root)
        }
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("f").path))
    }

    /// Making a leftover tree removable never changes the permissions of what a symlink in it points at.
    @Test func resetDestination_neverFollowsSymlinks() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("xs-link-\(UUID().uuidString)")
        let root = base.appendingPathComponent("backup"), dest = root.appendingPathComponent("Library")
        let external = base.appendingPathComponent("secret")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try Data("s".utf8).write(to: external)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: external.path)
        try FileManager.default.createSymbolicLink(at: dest.appendingPathComponent("link"), withDestinationURL: external)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: external.path)
            try? FileManager.default.removeItem(at: base)
        }
        try AppDataContainer.resetDestination(dest, within: root)
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: external.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o777 == 0o400)
        #expect(FileManager.default.fileExists(atPath: external.path))
        #expect(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("link").path))
    }

    @Test func pull_retryStartsFromACleanDestination() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("xs-leftover-\(UUID().uuidString)")
        let dest = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = LeftoverRunner()
        try await AppDataContainer(runner: runner, copyRetryDelay: .zero)
            .pull(signedBundleID: "b", deviceID: "D1", relativePath: "Library", to: dest, within: root)
        #expect(runner.attempts == 2)
        #expect(runner.sawLeftover == false)
        #expect(runner.destExisted == true)
    }

    private func container(_ runner: ContainerRunner) -> AppDataContainer {
        AppDataContainer(runner: runner, copyRetryDelay: .zero) // no sleeping in tests
    }

    @Test func listFiles_parsesEntriesWithSizeAndDate() async throws {
        let runner = ContainerRunner()
        let files: [[String: Any]] = [
            ["relativePath": "Documents", "resources": ["isDirectory": true], "metadata": [:]],
            ["relativePath": "Documents/a.db", "resources": ["isDirectory": false],
             "metadata": ["size": 1234, "lastModDate": "2026-11-09T09:00:00.000Z"]],
        ]
        runner.listing = try JSONSerialization.data(withJSONObject: ["result": ["files": files]])
        let entries = try #require(try await container(runner).listFiles(signedBundleID: "com.x.app.T1", deviceID: "D1"))
        #expect(entries.count == 2)
        #expect(entries[0].isDirectory)
        #expect(entries[1].relativePath == "Documents/a.db")
        #expect(entries[1].size == 1234)
        #expect(entries[1].modified == ISO8601DateFormatter().date(from: "2026-11-09T09:00:00Z"))
        #expect(runner.calls[0] == ["devicectl", "device", "info", "files", "--device", "D1", "--domain-type", "appDataContainer",
                                    "--domain-identifier", "com.x.app.T1", "--json-output", runner.calls[0].last!])
    }

    @Test func listFiles_returnsNilWhenListingUnavailable() async throws {
        let runner = ContainerRunner()
        runner.result = CommandResult(status: 1, stdout: Data(), stderr: "ERROR: not supported")
        #expect(try await container(runner).listFiles(signedBundleID: "b", deviceID: "D1") == nil)
        let ok = ContainerRunner()
        ok.listing = Data("{\"result\":{}}".utf8)
        #expect(try await container(ok).listFiles(signedBundleID: "b", deviceID: "D1") == nil)
    }

    @Test func pull_buildsCopyFromArgs() async throws {
        let runner = ContainerRunner()
        try await container(runner).pull(signedBundleID: "b.T", deviceID: "D1", relativePath: "Documents/a.db", to: URL(fileURLWithPath: "/tmp/x/a.db"))
        #expect(runner.calls == [["devicectl", "device", "copy", "from", "--device", "D1", "--domain-type", "appDataContainer",
                                  "--domain-identifier", "b.T", "--source", "Documents/a.db", "--destination", "/tmp/x/a.db"]])
    }

    @Test func push_buildsCopyToArgs() async throws {
        let runner = ContainerRunner()
        try await container(runner).push(signedBundleID: "b.T", deviceID: "D1", from: URL(fileURLWithPath: "/tmp/x/a.db"), relativePath: "Documents/a.db")
        #expect(runner.calls == [["devicectl", "device", "copy", "to", "--device", "D1", "--domain-type", "appDataContainer",
                                  "--domain-identifier", "b.T", "--source", "/tmp/x/a.db", "--destination", "Documents/a.db"]])
    }

    @Test func pull_failureThrows() async {
        let runner = ContainerRunner()
        runner.result = CommandResult(status: 1, stdout: Data(), stderr: "ERROR: The device is not currently reachable")
        await #expect(throws: XSideError.self) {
            try await container(runner).pull(signedBundleID: "b", deviceID: "D1", relativePath: "a", to: URL(fileURLWithPath: "/tmp/a"))
        }
    }

    /// Force-quitting the app mid-backup interrupts the running `devicectl copy`; the container stays
    /// readable once the app is dead, so the copy is retried and the backup finishes (Anthony: killing
    /// the app must not cut the operation).
    @Test func pull_retriesAnInterruptedCopy() async throws {
        let runner = ContainerRunner()
        runner.copyFailuresRemaining = 1 // the kill interrupts the first attempt
        try await container(runner).pull(signedBundleID: "b.T", deviceID: "D1", relativePath: "Library", to: URL(fileURLWithPath: "/tmp/x"))
        let copies = runner.calls.filter { $0.starts(with: ["devicectl", "device", "copy"]) }
        #expect(copies.count == 2) // failed once, retried, succeeded
    }

    @Test func pull_givesUpAfterRepeatedFailures() async {
        let runner = ContainerRunner()
        runner.copyFailuresRemaining = 99 // never recovers
        await #expect(throws: XSideError.self) {
            try await container(runner).pull(signedBundleID: "b", deviceID: "D1", relativePath: "a", to: URL(fileURLWithPath: "/tmp/a"))
        }
        let copies = runner.calls.filter { $0.starts(with: ["devicectl", "device", "copy"]) }
        #expect(copies.count == 3) // bounded: one try plus two retries
    }

    private func processList(_ items: [(String, Int)]) -> Data {
        let list = items.map { ["executable": $0.0, "processIdentifier": $0.1] as [String: Any] }
        return try! JSONSerialization.data(withJSONObject: ["result": ["runningProcesses": list]])
    }

    @Test func terminate_terminatesMatchingPIDWhenRunning() async throws {
        let runner = ContainerRunner()
        runner.processes = processList([
            ("file:///private/var/containers/Bundle/Application/Y/Other.app/PlugIns/W.appex/Demo", 5),
            ("file:///private/var/containers/Bundle/Application/X/Demo%20App.app/Demo%20App", 4242),
        ])
        try await container(runner).terminate(executable: "Demo App", deviceID: "D1")
        #expect(runner.calls.count == 2)
        #expect(runner.calls[1] == ["devicectl", "device", "process", "terminate", "--device", "D1", "--pid", "4242"])
    }

    @Test func terminate_noMatchingProcess_doesNotTerminateOrThrow() async throws {
        let runner = ContainerRunner()
        runner.processes = processList([("file:///private/var/containers/Bundle/Application/Y/Other.app/Other", 7)])
        try await container(runner).terminate(executable: "Demo", deviceID: "D1")
        #expect(runner.calls.count == 1)
        #expect(runner.calls[0].starts(with: ["devicectl", "device", "info", "processes"]))
    }

    @Test func terminate_throwsWhenProcessListingFails() async {
        let runner = ContainerRunner()
        runner.processesResult = CommandResult(status: 1, stdout: Data(), stderr: "ERROR: The device is not currently reachable")
        await #expect(throws: XSideError.self) {
            try await container(runner).terminate(executable: "Demo", deviceID: "D1")
        }
        #expect(runner.calls.count == 1)
    }
}
