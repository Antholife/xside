import Testing
import Foundation
@testable import XSideCore

/// `copyTargets` groups a container's files into the fewest devicectl copies: a whole directory in
/// one call wherever no excluded subtree (caches, tmp) lies within it, so an app with hundreds of
/// tiny files is pulled in a handful of calls instead of one per file.
@Suite struct BackupCopyTargetsTests {
    private func file(_ path: String, _ size: Int) -> ContainerEntry {
        ContainerEntry(relativePath: path, isDirectory: false, size: size, modified: nil)
    }
    private func dir(_ path: String) -> ContainerEntry {
        ContainerEntry(relativePath: path, isDirectory: true, size: nil, modified: nil)
    }

    @Test func groupsCleanDirectoriesDescendsExcludedAncestorsKeepsTopLevelFiles() {
        let entries = [
            dir("Documents"), file("Documents/a", 1), file("Documents/sub/b", 2),
            dir("Library"), dir("Library/Preferences"), file("Library/Preferences/p", 3),
            file("Library/Caches/c", 99),  // excluded
            file("tmp/x", 5),              // excluded
            file("top.plist", 7),          // a file directly under the (split) root
        ]
        let targets = BackupService.copyTargets(entries, excluded: ["tmp/", "Library/Caches/"])
        #expect(targets == [
            BackupService.CopyTarget(path: "Documents/", isDirectory: true, files: 2, bytes: 3),
            BackupService.CopyTarget(path: "Library/Preferences/", isDirectory: true, files: 1, bytes: 3),
            BackupService.CopyTarget(path: "top.plist", isDirectory: false, files: 1, bytes: 7),
        ])
    }

    /// iOS's dyld closure cache is rebuilt by the system and is no data of the person's: never backed
    /// up, even with caches included. It is also written read-only, so a copy retry into a destination
    /// already holding it failed with « Permission denied » (YouTube's pre-update backup, 2026-12-14).
    @Test func dyldCacheIsNeverBackedUpEvenWithCaches() {
        let entries = [
            file("Library/Caches/com.apple.dyld/YouTube.dyld4", 50),
            file("Library/Caches/com.google.ios.youtube/feed.db", 9),
            file("Library/Preferences/p", 3),
        ]
        let targets = BackupService.copyTargets(entries, excluded: BackupService.excludedPrefixes(includeCaches: true))
        #expect(!targets.contains { $0.path.hasPrefix("Library/Caches/com.apple.dyld") })
        #expect(!targets.contains { $0.path == "Library/" || $0.path == "Library/Caches/" })
        #expect(targets.contains { $0.path == "Library/Caches/com.google.ios.youtube/" })
        #expect(targets.contains { $0.path == "Library/Preferences/" })
    }

    /// No dyld cache in the listing: Library/ is copied whole, as before it was excluded, instead of
    /// one copy per child of Library/ and Library/Caches/.
    @Test func dyldExclusionSplitsNothingWhenItIsNotThere() {
        let entries = [
            file("Documents/a", 1),
            file("Library/Caches/com.google.ios.youtube/feed.db", 9),
            file("Library/Caches/loose1", 1), file("Library/Caches/loose2", 1),
            file("Library/Preferences/p", 3),
        ]
        let targets = BackupService.copyTargets(entries, excluded: BackupService.excludedPrefixes(includeCaches: true))
        #expect(targets.map(\.path) == ["Documents/", "Library/"])
    }

    @Test func wholeRootWhenNothingExcludedWithin() {
        // includeCaches on, no tmp in the tree: the root itself has no excluded subtree, one copy.
        let entries = [file("Documents/a", 1), file("Library/Caches/c", 2)]
        let targets = BackupService.copyTargets(entries, excluded: [])
        #expect(targets == [BackupService.CopyTarget(path: "", isDirectory: true, files: 2, bytes: 3)])
    }

    @Test func excludedFilesNeverProduceATarget() {
        let entries = [file("tmp/a", 1), file("Library/Caches/b", 2)]
        #expect(BackupService.copyTargets(entries, excluded: ["tmp/", "Library/Caches/"]).isEmpty)
    }
}
