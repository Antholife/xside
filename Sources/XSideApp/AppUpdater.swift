import Foundation
import XSideCore

/// Why an app update was not installed by itself: the engine words the notification from this.
enum NotifyReason: Sendable, Equatable { case prerelease, suspect, notifyMode }

enum AppUpdateResult: Sendable, Equatable {
    case installed(version: String)
    case notify(version: String, reason: NotifyReason)
    case incompatible
    case failed(String)
}

enum TweakUpdateResult: Sendable, Equatable {
    case installed(version: String)
    /// The downloaded package is byte-identical to the one in the pool: nothing to do, not a failure.
    case upToDate(version: String)
    case notify(version: String, reason: NotifyReason)
    case incompatible
    case failed(String)
}

extension AppModel {
    /// Downloads a found `.deb` of a tracked tweak, checks it is the same tweak, and swaps it into
    /// the app's pool only when the tweak is on auto AND the release is stable with a usable
    /// verdict. Otherwise says why it did not; the engine posts the notification.
    func applyTweakUpdate(old: TweakPackage, recordID: UUID, device: Device, found: FoundRelease, stable: Bool, userInitiated: Bool = false, approved: Set<NotifyReason> = [], progress: (@Sendable (Double) -> Void)? = nil) async -> TweakUpdateResult {
        let fm = FileManager.default
        let work = libraryRoot.appendingPathComponent(AppLibrary.stagingFolder).appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: work) }
        let deb = work.appendingPathComponent("update.deb")
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            try await UpdateApply.downloadAsset(found.asset, kind: .deb, to: deb, fetcher: repoFetcher, progress: progress)
        } catch {
            return .failed("download: \(error)")
        }
        // Checked from a scratch copy first: a wrong one never enters the app's pool.
        let scratch = work.appendingPathComponent("scratch")
        let checked: TweakPackage
        do {
            checked = try await TweakAnalyzer.analyze(deb, into: scratch, runner: runner, now: Date())
        } catch {
            return .failed("analyze: \(error)")
        }
        guard UpdateApply.packageIDMatches(checked.packageID, oldPackageID: old.packageID) else { return .incompatible }
        guard let record = records.first(where: { $0.id == recordID }) else { return .failed("the app is gone") }
        let version = checked.version ?? found.tag
        let verdict = TweakClassifier.verdict(checked, entryContext(record, old.id, on: device.id))
        let isAuto = old.updateSource?.mode == .auto
        // Injected code: its binaries are scanned (from the scratch copy) before anything is written.
        // Fails closed: an incomplete scan counts as a sign.
        let hasSigns = !IPAContentScanner.warningScan(of: checked, in: scratch).isClean
        var suspect = hasSigns
        if case .incompatible = verdict { suspect = true }
        if userInitiated {
            // The click is the mode's approval; a prerelease and a suspect content each need their own.
            if !stable && !approved.contains(.prerelease) { return .notify(version: version, reason: .prerelease) }
            if suspect && !approved.contains(.suspect) { return .notify(version: version, reason: .suspect) }
        } else if !(isAuto && UpdateApply.tweakAutoAllowed(verdict: verdict, stable: stable, hasSigns: hasSigns)) {
            let reason: NotifyReason = !stable ? .prerelease : (suspect ? .suspect : .notifyMode)
            return .notify(version: version, reason: reason)
        }
        do {
            // Same path as the manual replace: store in the pool (comes back as `replacing`), swap.
            let (package, replacing) = try await library.addTweak(deb, recordID: recordID, deviceIDs: [], runner: runner, now: Date())
            guard replacing != nil else { return .upToDate(version: version) }
            try await library.replaceTweak(old.id, with: package, recordID: recordID)
            await reloadRecords()
            refreshNow(RefreshJob(recordID: recordID, deviceID: device.id), isUpdate: true)
            return .installed(version: version)
        } catch {
            return .failed("install: \(error)")
        }
    }

    /// Downloads a found release of an app, checks it is the same app, and installs it over the
    /// installed one only when the app is on auto AND the release is stable with no warning sign.
    /// Otherwise says why it did not; the engine posts the notification.
    func applyAppUpdate(record: AppRecord, device: Device, found: FoundRelease, stable: Bool, userInitiated: Bool = false, approved: Set<NotifyReason> = [], progress: (@Sendable (Double) -> Void)? = nil) async -> AppUpdateResult {
        let fm = FileManager.default
        let work = libraryRoot.appendingPathComponent(AppLibrary.stagingFolder).appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: work) }
        let ipa = work.appendingPathComponent("update.ipa")
        let info: AppInfo
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            #if DEBUG
            // Debug switch to test the modal's « Réessayer » on a download failure (Anthony): set
            // XSIDE_FAIL_UPDATE_DOWNLOAD=1 before launching XSide and every update download fails.
            if ProcessInfo.processInfo.environment["XSIDE_FAIL_UPDATE_DOWNLOAD"] == "1" {
                throw XSideError.invalidIPA("forced update download failure (XSIDE_FAIL_UPDATE_DOWNLOAD)")
            }
            #endif
            try await UpdateApply.downloadAsset(found.asset, kind: .ipa, to: ipa, fetcher: repoFetcher, progress: progress)
        } catch {
            return .failed("download: \(error)")
        }
        do {
            info = try await IPAImporter.inspect(ipa: ipa, runner: runner)
        } catch {
            return .failed("inspect: \(error)")
        }
        guard UpdateApply.bundleIDMatches(info.bundleID, originalBundleID: record.originalBundleID) else {
            return .incompatible
        }
        let version = info.version ?? found.tag
        // Per device: this device's own « notify / auto » (its inApp), falling back to the shared
        // source default. route() already honored the per-device mode to reach the auto path; without
        // honoring it here too, a device set to auto on the phone (which no longer mirrors to
        // source.mode) is downgraded to a notification and never auto-installs.
        let isAuto = (record.installations.first { $0.deviceID == device.id }?.inApp?.updateMode.value
                      ?? record.updateSource?.mode) == .auto
        let allowed = UpdateApply.autoAllowed(content: info.content, stable: stable)
        if userInitiated {
            // The click is the mode's approval; a prerelease and a suspect content each need their own.
            if !stable && !approved.contains(.prerelease) { return .notify(version: version, reason: .prerelease) }
            if !UpdateApply.autoAllowed(content: info.content, stable: true) && !approved.contains(.suspect) {
                return .notify(version: version, reason: .suspect)
            }
        } else if !(isAuto && allowed) {
            let reason: NotifyReason = !stable ? .prerelease : (isAuto ? .suspect : .notifyMode)
            return .notify(version: version, reason: reason)
        }
        // Safety snapshot of the version installed NOW, before the update replaces it. When it fails,
        // an automatic update waits for the person (offered instead); a clicked one goes on, said.
        guard await backUpBeforeUpdate(record: record, device: device, userInitiated: userInitiated) else {
            return .notify(version: version, reason: .notifyMode)
        }
        do {
            // No `importedInto`: that would reinstall the stored (old) IPA. Without it the new IPA is
            // imported over the record found by bundle id (same id, options and data kept).
            // The release goes with the signing: the device's baseline and the phone's Status show it
            // as soon as the app is signed, not the previous one until `markInstalled` runs.
            let updated = try await importAndInstall(ipa, on: device, isUpdate: true,
                                                     installedRelease: InstalledRelease(found, expectedVersion: info.version))
            guard UpdateApply.applied(storedVersion: updated.version, expected: info.version) else {
                return .failed("update not applied: stored \(updated.version ?? "nil") != \(info.version ?? "nil")")
            }
            keepDownloadedIPA(from: ipa, appName: info.name, tag: found.tag, recordID: record.id)
            return .installed(version: version)
        } catch {
            return .failed("install: \(error)")
        }
    }

    /// Runs the existing backup of the currently installed version before an app update. Skipped when
    /// the setting is off or the device has no installation of the app yet (nothing to save). False:
    /// the backup failed and nobody clicked, so the update must not install on its own (it would
    /// replace the data with no snapshot); a clicked update goes on, with a toast.
    private func backUpBeforeUpdate(record: AppRecord, device: Device, userInitiated: Bool) async -> Bool {
        let live = records.first(where: { $0.id == record.id }) ?? record
        guard let installation = live.installations.first(where: { $0.deviceID == device.id }) else { return true }
        // Per device: this device's own « Sauvegarder avant une mise à jour » / « Sauvegarder les
        // données » (its inApp), falling back to the shared app options. Reading only the shared value
        // could skip the safety snapshot for a device that enabled it per-device (data-loss risk).
        let inApp = installation.inApp
        guard AppManagement.shouldBackUpBeforeUpdate(override: inApp?.backupBeforeUpdate.value ?? live.options.backupBeforeUpdate,
                                                     default: Self.setting(Self.backupBeforeUpdateDefaultKey),
                                                     backupData: inApp.map { $0.backupData.value } ?? live.options.backupData) else { return true }
        switch await backUpNow(AppEntry(record: live, installation: installation)) {
        case .saved, .unchanged, .cancelled: return true
        case .failed:
            guard userInitiated else {
                Self.updateLogger.notice("pre-update backup failed for \(live.displayName, privacy: .public); not updating on its own")
                return false
            }
            Self.updateLogger.notice("pre-update backup failed for \(live.displayName, privacy: .public); updating anyway")
            showToast(L("toast.backupBeforeUpdateFailed"))
            return true
        }
    }
}
