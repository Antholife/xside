import Testing
@testable import XSideCore

@Suite struct DownloadKeepTests {
    @Test func fileName_appAndTagWithOriginalExtension() {
        #expect(DownloadKeep.fileName(appName: "YTKACE", tag: "v1.1.8",
                                      assetName: "YTKACE_1.1.8_YouTube_21.46.3.ipa") == "YTKACE_1.1.8.ipa")
    }

    @Test func fileName_dropsLeadingVFromTag() {
        #expect(DownloadKeep.fileName(appName: "App", tag: "V2.0", assetName: "x.ipa") == "App_2.0.ipa")
    }

    @Test func fileName_blankAppKeepsAssetName() {
        #expect(DownloadKeep.fileName(appName: "   ", tag: "v1", assetName: "weird-name.ipa") == "weird-name.ipa")
        #expect(DownloadKeep.fileName(appName: nil, tag: "v1", assetName: "weird-name.ipa") == "weird-name.ipa")
    }

    @Test func fileName_sanitizesSeparatorsAndCollapsesSpaces() {
        #expect(DownloadKeep.fileName(appName: "My/App : Pro", tag: "v3", assetName: "a.ipa") == "My App Pro_3.ipa")
    }

    @Test func fileName_emptyTagStillNamesTheApp() {
        #expect(DownloadKeep.fileName(appName: "App", tag: "", assetName: "a.ipa") == "App.ipa")
    }

    @Test func fileName_blankAppStripsTraversalFromAssetName() {
        #expect(DownloadKeep.fileName(appName: nil, tag: "v1", assetName: "../../etc/passwd.ipa") == "passwd.ipa")
        #expect(DownloadKeep.fileName(appName: "  ", tag: "v1", assetName: "a/b/c.ipa") == "c.ipa")
    }

    @Test func fileName_assetNameReducingToNothingFallsBack() {
        #expect(DownloadKeep.fileName(appName: nil, tag: "v1", assetName: "..") == "download.ipa")
    }

    @Test func safeName_keepsLastComponentOnly() {
        #expect(DownloadKeep.safeName("../../x.ipa") == "x.ipa")
        #expect(DownloadKeep.safeName("plain.ipa") == "plain.ipa")
    }

    @Test func safeName_mapsDotsAndEmptyToFallback() {
        #expect(DownloadKeep.safeName("..") == "download.ipa")
        #expect(DownloadKeep.safeName(".") == "download.ipa")
        #expect(DownloadKeep.safeName("") == "download.ipa")
        #expect(DownloadKeep.safeName("/", fallback: "x.ipa") == "x.ipa")
    }

    @Test func disambiguate_returnsNameWhenFree() {
        #expect(DownloadKeep.disambiguate("App_1.ipa", existing: ["Other.ipa"]) == "App_1.ipa")
    }

    @Test func disambiguate_addsCounterBeforeExtension() {
        #expect(DownloadKeep.disambiguate("App_1.ipa", existing: ["App_1.ipa"]) == "App_1 (2).ipa")
        #expect(DownloadKeep.disambiguate("App_1.ipa", existing: ["App_1.ipa", "App_1 (2).ipa"]) == "App_1 (3).ipa")
    }

    // « Remplacer la version précédente »: only the file XSide itself kept last for this app, and only
    // in the folder chosen now (Anthony: 14 updates must not leave 14 IPAs).

    @Test func previousToRemove_replaceRemovesTheLastKeptFile() {
        #expect(DownloadKeep.previousToRemove(tracked: "/K/YouTube_1.2.1.ipa", kept: "/K/YouTube_1.2.2.ipa",
                                              folder: "/K", replace: true) == "/K/YouTube_1.2.1.ipa")
    }

    @Test func previousToRemove_keepAllRemovesNothing() {
        #expect(DownloadKeep.previousToRemove(tracked: "/K/YouTube_1.2.1.ipa", kept: "/K/YouTube_1.2.2.ipa",
                                              folder: "/K", replace: false) == nil)
    }

    @Test func previousToRemove_nothingTrackedRemovesNothing() {
        #expect(DownloadKeep.previousToRemove(tracked: nil, kept: "/K/YouTube_1.2.2.ipa", folder: "/K", replace: true) == nil)
    }

    @Test func previousToRemove_neverTheFileJustKept() {
        // Same version kept twice lands on the same path: it must not delete what it just wrote.
        #expect(DownloadKeep.previousToRemove(tracked: "/K/YouTube_1.2.2.ipa", kept: "/K/YouTube_1.2.2.ipa",
                                              folder: "/K", replace: true) == nil)
    }

    @Test func previousToRemove_notOutsideTheFolderChosenNow() {
        // The folder changed since: the old copy belongs to the old folder, it stays.
        #expect(DownloadKeep.previousToRemove(tracked: "/Old/YouTube_1.2.1.ipa", kept: "/K/YouTube_1.2.2.ipa",
                                              folder: "/K", replace: true) == nil)
        // A path that only starts like the folder is not in it.
        #expect(DownloadKeep.previousToRemove(tracked: "/K2/YouTube_1.2.1.ipa", kept: "/K/YouTube_1.2.2.ipa",
                                              folder: "/K", replace: true) == nil)
        // Nor one in a subfolder of it.
        #expect(DownloadKeep.previousToRemove(tracked: "/K/sub/YouTube_1.2.1.ipa", kept: "/K/YouTube_1.2.2.ipa",
                                              folder: "/K", replace: true) == nil)
    }
}
