import Foundation
import Testing
@testable import XSideCore

struct WhatsNewTests {
    @Test func showsOnceAfterAnUpdateWithNotes() {
        #expect(WhatsNew.decide(current: "1.0.1", lastSeen: nil, setupDone: true, hasNotes: true) == .show)
        #expect(WhatsNew.decide(current: "1.0.1", lastSeen: "1.0.0", setupDone: true, hasNotes: true) == .show)
        #expect(WhatsNew.decide(current: "1.0.1", lastSeen: "1.0.1", setupDone: true, hasNotes: true) == .nothing)
    }

    @Test func aFreshInstallSeesNothingNew() {
        #expect(WhatsNew.decide(current: "1.0.1", lastSeen: nil, setupDone: false, hasNotes: true) == .markSeen)
    }

    @Test func aVersionWithoutNotesIsJustRemembered() {
        #expect(WhatsNew.decide(current: "1.0.2", lastSeen: "1.0.1", setupDone: true, hasNotes: false) == .markSeen)
    }

    // MARK: The notes (the items live in the app target: check the resources and the list)

    private static var repo: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func strings(_ lang: String) throws -> [String: String] {
        let url = repo.appendingPathComponent("App/Resources/\(lang).lproj/Localizable.strings")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        return plist as? [String: String] ?? [:]
    }

    /// The window shows only the running version's notes: one entry, the current version, and
    /// every key it uses exists in both languages, without an em-dash.
    @Test func whatsNewListsOnlyTheCurrentVersion() throws {
        let view = try String(contentsOf: Self.repo.appendingPathComponent("Sources/XSideApp/Views/WhatsNewView.swift"),
                              encoding: .utf8)
        let plist = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: Self.repo.appendingPathComponent("App/Info.plist")), format: nil) as? [String: Any]
        let version = try #require(plist?["CFBundleShortVersionString"] as? String)
        #expect(view.components(separatedBy: "ReleaseNotes(version: ").count == 2)
        #expect(view.contains("ReleaseNotes(version: \"\(version)\""))
        let en = try Self.strings("en"), fr = try Self.strings("fr")
        let used = view.components(separatedBy: "L(\"whatsNew.").dropFirst().compactMap { $0.components(separatedBy: "\"").first }
        #expect(used.count >= 4)
        for key in used.map({ "whatsNew." + $0 }) {
            for (lang, table) in [("en", en), ("fr", fr)] {
                let value = table[key]
                #expect(value?.isEmpty == false, "\(key) missing in \(lang)")
                #expect(value?.contains("\u{2014}") != true, "\(key) has an em-dash in \(lang)")
            }
        }
    }
}
