import Testing
import Foundation
@testable import XSideCore

/// Plays devicectl over a scripted container tree: lists it (unless `listable` is false),
/// copies files out of it into the pull destination, and records every call in order.
private final class TreeRunner: CommandRunning, @unchecked Sendable {
    var tree: [String: String] = [:]
    var listable = true
    var fileOnly = false
    private let lock = NSLock()
    private(set) var calls: [[String]] = []
    private(set) var pulled: [String] = []

    func run(_ executable: String, _ arguments: [String], cwd: URL?, timeout: Duration) async throws -> CommandResult {
        lock.withLock { calls.append(arguments) }
        let ok = CommandResult(status: 0, stdout: Data(), stderr: "")
        if arguments.starts(with: ["devicectl", "device", "info", "files"]) {
            guard listable, let i = arguments.firstIndex(of: "--json-output") else { return CommandResult(status: 1, stdout: Data(), stderr: "nope") }
            var dirs = Set<String>()
            for p in tree.keys { var c = p; while c.contains("/") { c = String(c[..<c.lastIndex(of: "/")!]); dirs.insert(c) } }
            let files = (fileOnly ? [] : dirs.map { ["relativePath": $0, "resources": ["isDirectory": true], "metadata": [:]] as [String: Any] })
                + tree.map { ["relativePath": $0.key, "resources": ["isDirectory": false], "metadata": ["size": $0.value.count]] as [String: Any] }
            try JSONSerialization.data(withJSONObject: ["result": ["files": files]]).write(to: URL(fileURLWithPath: arguments[i + 1]))
            return ok
        }
        if arguments.starts(with: ["devicectl", "device", "info", "processes"]) {
            if let i = arguments.firstIndex(of: "--json-output") {
                try Data("{\"result\":{\"runningProcesses\":[]}}".utf8).write(to: URL(fileURLWithPath: arguments[i + 1]))
            }
            return ok
        }
        if arguments.starts(with: ["devicectl", "device", "copy", "from"]) {
            let src = arguments[arguments.firstIndex(of: "--source")! + 1]
            let dest = URL(fileURLWithPath: arguments[arguments.firstIndex(of: "--destination")! + 1])
            lock.withLock { pulled.append(src) }
            // Like devicectl, the destination's parent must already exist.
            guard FileManager.default.fileExists(atPath: dest.deletingLastPathComponent().path) else {
                return CommandResult(status: 1, stdout: Data(), stderr: "no such destination directory")
            }
            for (p, content) in tree where src == "/" || p == src || p.hasPrefix(src + "/") {
                let rel = src == "/" ? p : (p == src ? "" : String(p.dropFirst(src.count + 1)))
                let target = rel.isEmpty ? dest : dest.appendingPathComponent(rel)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(content.utf8).write(to: target)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: target.path)
            }
        }
        return ok
    }
}

@Suite struct BackupServiceTests {
    private func make(_ runner: TreeRunner) -> (BackupService, AppDataBackup, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bs-\(UUID().uuidString)")
        let store = AppDataBackup(root: root)
        return (BackupService(store: store, container: AppDataContainer(runner: runner), listingRetryDelay: .zero), store, root)
    }

    private func files(_ dir: URL) -> Set<String> {
        var out = Set<String>()
        for case let rel as String in FileManager.default.enumerator(atPath: dir.path) ?? NSEnumerator() {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent(rel).path, isDirectory: &isDir), !isDir.boolValue { out.insert(rel) }
        }
        return out
    }

    /// The Mac's disk ignores case and Unicode normalization, the device's doesn't: two paths distinct
    /// there would land on one folder here, and a link copied by the first could carry the second's
    /// files out of the backup. Such a listing is refused before anything is copied.
    @Test func backUp_refusesPathsThatCollideOnTheMac() async throws {
        // The fake device's tree is a [String: String], where Swift merges canonically equivalent keys,
        // so it can only show the case pair; the Unicode-normalization pair is covered by macCollision's
        // own test, on an array like the real listing.
        for pair in [("Foo/a", "foo/b"), ("Library/Prefs/x", "library/prefs/y")] {
            let runner = TreeRunner()
            runner.tree[pair.0] = "1"
            runner.tree[pair.1] = "2"
            let (service, _, root) = make(runner)
            defer { try? FileManager.default.removeItem(at: root) }
            await #expect(throws: XSideError.self) {
                _ = try await service.backUp(signedBundleID: "b", deviceID: "D", deviceName: "n", appVersion: nil,
                                             includeCaches: true)
            }
            #expect(runner.pulled.isEmpty)
        }
    }

    @Test func macCollision_onlyForPathsTheMacCannotTellApart() {
        #expect(AppDataContainer.macCollision(in: ["Foo/a", "foo/b"]) != nil)
        #expect(AppDataContainer.macCollision(in: ["caf\u{E9}", "cafe\u{301}"]) != nil)
        #expect(AppDataContainer.macCollision(in: ["Documents/a", "Documents/b", "Library/a"]) == nil)
        #expect(AppDataContainer.macCollision(in: ["caf\u{E9}", "cafe"]) == nil)       // é and e stay distinct
        #expect(AppDataContainer.macCollision(in: ["Documents", "Documents/a"]) == nil) // the same folder twice
    }

    @Test func backUp_excludesTmpAndCachesWhenOff() async throws {
        let runner = TreeRunner()
        runner.tree = ["Documents/f": "1", "tmp/x": "2", "Library/Caches/c": "3", "Library/Prefs/p": "4"]
        let (service, store, root) = make(runner)
        defer { try? FileManager.default.removeItem(at: root) }
        let off = try #require(try await service.backUp(signedBundleID: "b.T", deviceID: "D", deviceName: "iPhone", appVersion: "1", includeCaches: false))
        let offDir = await store.snapshotDir(off)
        #expect(files(offDir) == ["Documents/f", "Library/Prefs/p"])
        runner.tree["Documents/f"] = "changed"
        let on = try #require(try await service.backUp(signedBundleID: "b.T", deviceID: "D", deviceName: "iPhone", appVersion: "1", includeCaches: true))
        let onDir = await store.snapshotDir(on)
        #expect(files(onDir) == ["Documents/f", "Library/Prefs/p", "Library/Caches/c"])
    }

    @Test func backUp_fileOnlyListingKeepsPreferencesDropsCachesAndTmp() async throws {
        let runner = TreeRunner()
        runner.fileOnly = true
        runner.tree = ["Documents/save.dat": "1", "Library/Preferences/app.plist": "2", "Library/Caches/img.bin": "3", "tmp/scratch": "4"]
        let (service, store, root) = make(runner)
        defer { try? FileManager.default.removeItem(at: root) }
        let s = try #require(try await service.backUp(signedBundleID: "b.T", deviceID: "D", deviceName: "n", appVersion: nil, includeCaches: false))
        let dir = await store.snapshotDir(s)
        #expect(files(dir) == ["Documents/save.dat", "Library/Preferences/app.plist"])
    }

    @Test func backUp_returnsNilWhenUnchanged() async throws {
        let runner = TreeRunner()
        runner.tree = ["Documents/f": "1"]
        let (service, store, root) = make(runner)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await service.backUp(signedBundleID: "b.T", deviceID: "D", deviceName: "n", appVersion: nil, includeCaches: false)
        let second = try await service.backUp(signedBundleID: "b.T", deviceID: "D", deviceName: "n", appVersion: nil, includeCaches: false)
        #expect(second == nil)
        let all = await store.list()
        #expect(all.count == 1)
    }

    /// No listing, no backup: the listing is what every copy is checked against, so the old « copy
    /// everything unchecked » fallback is gone. Asked twice (the device may have blinked), then refused.
    @Test func backUp_refusesWhenTheListingStaysUnavailable() async throws {
        let runner = TreeRunner()
        runner.listable = false
        runner.tree = ["Documents/f": "1"]
        let (service, _, root) = make(runner)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: XSideError.self) {
            _ = try await service.backUp(signedBundleID: "b.T", deviceID: "D", deviceName: "n", appVersion: nil, includeCaches: false)
        }
        #expect(runner.pulled.isEmpty)
        #expect(runner.calls.filter { $0.starts(with: ["devicectl", "device", "info", "files"]) }.count == 2)
    }

    @Test func restore_terminatesThenPushes() async throws {
        let runner = TreeRunner()
        runner.tree = ["Documents/f": "1"]
        let (service, store, root) = make(runner)
        defer { try? FileManager.default.removeItem(at: root) }
        let s = try #require(try await service.backUp(signedBundleID: "b.T", deviceID: "D", deviceName: "n", appVersion: nil, includeCaches: false))
        _ = try await service.restore(s, toSignedBundleID: "b.T", deviceID: "D", executable: "App", clear: false)
        let processes = try #require(runner.calls.firstIndex { $0.starts(with: ["devicectl", "device", "info", "processes"]) })
        let push = try #require(runner.calls.firstIndex { $0.starts(with: ["devicectl", "device", "copy", "to"]) })
        #expect(processes < push)
        let call = runner.calls[push]
        let dir = await store.snapshotDir(s)
        #expect(call[call.firstIndex(of: "--source")! + 1] == dir.path)
    }

    @Test func restore_clearReportsOverlayWhenClearUnsupported() async throws {
        let runner = TreeRunner()
        runner.tree = ["Documents/f": "1"]
        let (service, _, root) = make(runner)
        defer { try? FileManager.default.removeItem(at: root) }
        let s = try #require(try await service.backUp(signedBundleID: "b.T", deviceID: "D", deviceName: "n", appVersion: nil, includeCaches: false))
        let result = try await service.restore(s, toSignedBundleID: "b.T", deviceID: "D", executable: "App", clear: true)
        #expect(result == .overlay)
    }
}

@Suite struct BackupSessionTests {
    private func snap(_ id: String, created: Double, installed: Double?) -> BackupSnapshot {
        BackupSnapshot(id: id, signedBundleID: "a", deviceID: "d", deviceName: "n", createdAt: Date(timeIntervalSince1970: created),
                       byteSize: 1, fileCount: 1, includedCaches: false, appVersion: nil,
                       cycleStartedAt: installed.map { Date(timeIntervalSince1970: $0) })
    }

    @Test func groupsByInstallEventNewestFirstAndMarksCurrent() {
        let day = 86_400.0
        let groups = BackupSession.group([
            snap("old1", created: 10 * day + 100, installed: 10 * day),
            snap("new1", created: 20 * day + 100, installed: 20 * day),
            snap("old2", created: 11 * day, installed: 10 * day),
            snap("none", created: 30 * day, installed: nil),
        ], calendar: Calendar(identifier: .gregorian))
        #expect(groups.count == 3)
        #expect(groups[0].snapshots.map(\.id) == ["new1"] && groups[0].isCurrent)
        #expect(groups[1].snapshots.map(\.id) == ["old2", "old1"] && !groups[1].isCurrent)
        #expect(groups[2].cycleStartedAt == nil && groups[2].snapshots.map(\.id) == ["none"])
    }

    @Test func refreshesInOneCycleStayOneSessionAndReinstallStartsANewOne() {
        // Snapshots of refreshes share the cycle start (firstInstalledAt); a fresh reinstall has a new one.
        let groups = BackupSession.group([
            snap("r1", created: 100, installed: 50), snap("r2", created: 200, installed: 50), snap("r3", created: 300, installed: 50),
            snap("fresh", created: 400, installed: 350),
        ], calendar: Calendar(identifier: .gregorian))
        #expect(groups.count == 2)
        #expect(groups[0].snapshots.map(\.id) == ["fresh"] && groups[0].isCurrent)
        #expect(groups[1].snapshots.count == 3)
    }

    /// The first snapshot of a cycle is taken in the same run as the install, with the install time's
    /// sub-second part; once the installation is saved (ISO 8601, whole seconds) and reloaded, later
    /// snapshots carry the truncated time. Same install: one session, not two (Anthony: « cycle
    /// actuel : installé le 23 nov » held only that day's backup, and the 10 déc one sat in another
    /// group under the same install date).
    @Test func subSecondDifferencesInTheInstallTimeAreOneSession() {
        let groups = BackupSession.group([
            snap("nov23", created: 817_142_702, installed: 817_142_600.558085),
            snap("nov30", created: 817_717_797, installed: 817_142_600),
            snap("dec10", created: 818_590_367, installed: 817_142_600),
        ], calendar: Calendar(identifier: .gregorian))
        #expect(groups.count == 1)
        #expect(groups[0].isCurrent)
        #expect(groups[0].snapshots.map(\.id) == ["dec10", "nov30", "nov23"])
        #expect(groups[0].cycleStartedAt == Date(timeIntervalSince1970: 817_142_600))
    }

    @Test func twoInstallsOnTheSameDayAreTwoSessions() {
        let day = 86_400.0
        let groups = BackupSession.group([
            snap("a", created: 10 * day + 100, installed: 10 * day + 3_600),
            snap("b", created: 10 * day + 9_000, installed: 10 * day + 7_200),
            snap("c", created: 10 * day + 9_100, installed: 10 * day + 7_200),
        ], calendar: Calendar(identifier: .gregorian))
        #expect(groups.count == 2)
        #expect(groups[0].snapshots.map(\.id) == ["c", "b"] && groups[0].isCurrent)
        #expect(groups[1].snapshots.map(\.id) == ["a"] && !groups[1].isCurrent)
    }
}
