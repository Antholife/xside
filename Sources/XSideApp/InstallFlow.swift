import Foundation
import Observation
import XSideCore

/// State of the install window for one `.ipa`. Lives in `AppModel` (not in view `@State`) so it
/// survives the `.id(language)` re-render.
@MainActor @Observable
final class InstallFlow {
    enum Phase: Equatable {
        case inspecting
        /// The file can't be installed at all (encrypted, not an app…).
        case rejected(String)
        /// Ready for input; `error` is the localized message of the last failed attempt.
        case editing(error: String?)
        /// Stage of the device being installed (`runs` has every device's status).
        case running(JobStage)
        /// Every targeted device ran: one success, or several devices (results in `runs`). A single
        /// device that failed goes back to `editing` instead.
        case finished
    }

    let ipa: URL
    var info: AppInfo?
    /// The app's own icon pulled out of the IPA (PNG in the temporary directory), if found.
    var appIcon: URL?
    /// Library record already imported from the same bundle id (second import of the same app).
    var existing: AppRecord?
    var phase: Phase = .inspecting
    /// Devices checked in the picker, in the order they were checked (the install order).
    var deviceIDs: [String] = [] {
        didSet { if deviceIDs != oldValue { onDevicesChanged?() } }
    }
    /// Set by `AppModel`: the tweaks' verdicts follow the selection wherever it changes (the
    /// picker, the default, the summary; mega review U1).
    @ObservationIgnored var onDevicesChanged: (() -> Void)?
    /// The user changed the selection: device list refreshes keep it instead of the default.
    var selectionEdited = false
    /// Last stage reported by the running install, to place a failure.
    var lastStage: JobStage = .preparing
    /// Where the last attempt failed, with the localized message.
    var failure: StepFailure?
    /// The run ends with the Wi-Fi check (first install over USB with Wi-Fi refresh on). Single
    /// device only: with several, the checks come after every install and aren't a step of each.
    var wifiStepPlanned = false
    var draft = OptionsDraft()
    /// The app's name as the install shows it: the one typed in step ②, else the .ipa's.
    var appDisplayName: String {
        draft.name.isEmpty ? info?.name ?? ipa.deletingPathExtension().lastPathComponent : draft.name
    }
    /// The XSide module in the app (step ⑤): the values every checked device gets. Prefilled from the app's
    /// last-used values, else the Mac defaults; only the values count (see `InAppSettings.adopting`).
    var inApp = AppModel.inAppDefaults(at: Date())
    /// The step ⑤ fields the user changed: the only ones a device that has the app adopts.
    var inAppTouched: Set<InAppField> = []
    /// Devices getting iPhone Duo compatibility (step ③), prefilled with those that have it.
    var duoDevices: Set<String> = []
    /// Devices getting "Simulate signed-out iCloud" (step ③), prefilled with those that have it.
    var iCloudDevices: Set<String> = []

    /// The tweaks of step ④, in load order: the app's own (already in the library, each device
    /// from its installation's list) and those added in this window (analysed into `tweakStaging`).
    var tweaks: [TweakDraft] = []
    /// Why the last files added couldn't be (orange lines in the section, never an alert).
    var tweakErrors: [String] = []
    /// Names of the files being analysed right now.
    var tweaksBeingAdded: [String] = []
    /// This window's folder for the tweaks added before Install (`AppLibrary.stagingFolder`),
    /// deleted when the flow ends.
    var tweakStaging: URL?

    /// Applies a step ⑤ change, remembering which fields it touched.
    func editInApp(_ change: (InAppSettings) -> InAppSettings) {
        let edited = change(inApp)
        inAppTouched.formUnion(edited.fields(differingFrom: inApp))
        inApp = edited
    }
    /// The step shown while editing. Indices below (`devicesStep`…`inAppStep`, then `dataStep`).
    var step = 0

    /// Named step indices, so inserting or moving a step is one place to change, not a dozen raw
    /// `case 2`s: devices, install options, compatibility fixes, tweaks, the XSide module in the app;
    /// then "Données" last when the app has a backup to restore.
    static let devicesStep = 0
    static let optionsStep = 1
    static let compatibilityStep = 2
    static let tweaksStep = 3
    static let inAppStep = 4
    /// Steps ①②③④ with Next/Back. False for an app already installed when "Revoir les options à
    /// chaque installation" is off: step ① then lists every option, with Edit, and Install.
    var reviewsSteps = true

    init(ipa: URL) { self.ipa = ipa }

    /// What to do with the app's saved data (the conditional last step "Données").
    enum DataChoice: Equatable {
        /// Restore this snapshot after the install.
        case restore(String)
        case none
        /// Delete the listed backups; nothing is restored.
        case delete
    }

    /// Backups of this app across every device of the account; loaded once the app is known.
    var dataSnapshots: [BackupSnapshot] = [] {
        didSet { if step >= stepCount { step = stepCount - 1 } }
    }
    /// The step "Données" exists only when there is something to restore.
    var hasRestorableBackup: Bool { !dataSnapshots.isEmpty }
    /// Set when the backups arrive: the most recent one, restored by default.
    var dataChoice: DataChoice = .none
    /// Snapshot the last run restores (nil: none), reused by "Retry failed".
    var runRestoreID: String?
    /// Snapshots to delete once the install succeeded ("Supprimer ces sauvegardes").
    var runDeleteBackupIDs: [String] = []

    /// Steps of the install window, in order: the five fixed ones, plus "Données" when there is a backup.
    static func stepCount(hasBackup: Bool) -> Int { hasBackup ? 6 : 5 }
    var stepCount: Int { Self.stepCount(hasBackup: hasRestorableBackup) }
    /// Index of the conditional "Données" step (always last, so 0-4 never move).
    static let dataStep = 5
    var isDataStep: Bool { hasRestorableBackup && step == Self.dataStep }

    /// True when a selected device already has the app: restoring would overlay its live data.
    var targetHasApp: Bool {
        InstallTargets.targetHasApp(selected: deviceIDs, installedOn: Set(existing?.installations.map(\.deviceID) ?? []))
    }

    /// Stores the backups found for the app. The most recent is preselected only when
    /// `defaultRestore` (the target has no copy of the app); otherwise nothing is restored by default.
    func setDataSnapshots(_ snapshots: [BackupSnapshot], defaultRestore: Bool = true) {
        let sorted = snapshots.sorted { $0.createdAt > $1.createdAt }
        dataSnapshots = sorted
        dataChoice = defaultRestore ? (sorted.first.map { .restore($0.id) } ?? .none) : .none
    }

    /// A GitHub link was typed but not confirmed (no variant chosen for the repo in the field now):
    /// « Suivant » / Install stop and point back to it. An invalid link counts as pending too.
    var updateLinkPending: Bool {
        let url = draft.updateSourceURL.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { return false }
        guard let repo = GitHubSource.parse(url) else { return true }
        return !(draft.updateVariant != nil && draft.updateVariantSource == repo)
    }
    /// Set when « Suivant »/Install was stopped by a pending link, to highlight the field; cleared on edit.
    var updateLinkError = false

    /// A valid source is configured but no release tag is chosen for what's being installed. On a
    /// reinstall of a sourced app the tag is cleared on purpose (XSide can't read it from the IPA),
    /// so the person re-confirms which release this is — otherwise the baseline would stay stale
    /// (Anthony: « force à définir le tag »). « Suivant »/Install stop on the options step until set.
    var needsInstalledTag: Bool {
        guard !updateLinkPending else { return false } // the link guard handles an unconfirmed source
        let url = draft.updateSourceURL.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty, GitHubSource.parse(url) != nil else { return false }
        return draft.updateInstalledTag == nil
    }
    /// Set when « Suivant »/Install was stopped because the release tag is unset, to prompt for it.
    var updateTagError = false
    /// Opens the « confirm the release » sheet (a known app's source needs its tag re-confirmed for
    /// the version being installed). Cleared when the sheet is dismissed.
    var promptForTag = false

    /// Shows step `index`; from the summary, editing turns the steps on.
    func go(to index: Int) {
        reviewsSteps = true
        step = min(max(index, 0), stepCount - 1)
    }

    /// The app gets no XSide features: its own choice, else the Mac's default.
    var withoutXSideFeatures: Bool {
        draft.withoutXSideFeatures ?? AppModel.withoutXSideFeaturesByDefault
    }

    /// Devices of the last run, in install order.
    var runs: [DeviceRun] = []
    /// Options of the last run, reused by "Retry failed".
    var runOptions = InstallOptions()
    /// XSide-in-app settings of the last run, reused by "Retry failed".
    var runInApp: InAppDraft?
    /// Devices of the last run getting iPhone Duo compatibility, reused by "Retry failed".
    var runDuo: Set<String> = []
    /// Devices of the last run getting "Simulate signed-out iCloud", reused by "Retry failed".
    var runICloud: Set<String> = []
    /// Each device's tweak list for the last run (by device id), reused by "Retry failed".
    var runTweaks: [String: [TweakUse]] = [:]
    /// The app has old 32-bit code to remove: its step is listed from the start.
    var runLegacy32 = false
    /// The last run installs the app without XSide's features (the progress says so).
    var runWithoutXSideFeatures: Bool {
        runOptions.resolvedWithoutXSideFeatures(default: AppModel.withoutXSideFeaturesByDefault)
    }
    /// The steps the last run passes over: the module step when the app goes without XSide's
    /// features (shown as skipped, not ticked: device feedback round 2, M4).
    var skippedRunSteps: Set<ProgressStep> { runWithoutXSideFeatures ? [.welcome] : [] }

    /// The steps of the last run on one device (nil: the only or first one): the iPhone Duo step
    /// when the option is on there. Wi-Fi verification is planned or not, never added later.
    func runSteps(for deviceID: String? = nil) -> [ProgressStep] {
        let id = deviceID ?? runs.first?.deviceID
        return ProgressStep.list(includingWifiCheck: wifiStepPlanned, includingDuo: id.map(runDuo.contains) ?? false,
                                 includingLegacy32: runLegacy32, includingICloud: id.map(runICloud.contains) ?? false,
                                 includingTweaks: id.map { runTweaks[$0]?.contains(where: \.enabled) == true } ?? false,
                                 includingRestore: runRestoreID != nil)
    }

    /// `skippedRunSteps`, and the Duo step on a device where it added nothing.
    func skippedSteps(for deviceID: String? = nil) -> Set<ProgressStep> {
        guard let outcome = duoOutcome(for: deviceID), !outcome.isAdded else { return skippedRunSteps }
        return skippedRunSteps.union([.duo])
    }

    func duoOutcome(for deviceID: String? = nil) -> DuoOutcome? {
        let id = deviceID ?? runs.first?.deviceID
        return runs.first { $0.deviceID == id }?.duoOutcome
    }
    /// Record this `.ipa` was imported into during this flow: later devices install it as is.
    var importedRecordID: UUID?

    /// The running install, cancelled by "Cancel install".
    @ObservationIgnored var runTask: Task<Void, Never>?
    /// The user cancelled the current (or last) run: its remaining devices don't start.
    var cancelRequested = false
    /// The last run was cancelled: the window says so instead of showing an error.
    var wasCancelled = false

    /// Devices whose trust guide is due if the install succeeds, judged when the run started.
    var trustDue: Set<String> = []
    /// For this install: open the app on the device after it, and the Trust page when needed.
    /// Prefilled from Settings > General (the defaults).
    var openAppAfter = AppModel.setting(AppModel.openAppAfterInstallKey)
    var openTrustPage = AppModel.setting(AppModel.openTrustSettingsKey)
    /// Devices getting their very first XSide install in this run (Wi-Fi check after it).
    var firstInstalls: Set<String> = []
    /// First-install guides due after this flow's successes, one per device.
    var guides: [FirstInstallGuide] = []
    /// Devices whose guide has been displayed.
    var shownGuides: Set<String> = []
    /// True once every first-install guide of this flow has been displayed.
    var guideSeen: Bool { guides.allSatisfy { shownGuides.contains($0.deviceID) } }

    /// The Wi-Fi reachability step, while the user hasn't finished or skipped it.
    var wifiCheck: WifiCheck?
    /// Device of the current Wi-Fi check.
    var wifiDeviceID: String?
    /// Devices whose Wi-Fi check comes after the current one.
    var wifiQueue: [String] = []

    var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    /// Running, or finished with a Wi-Fi check or a guide the user hasn't seen yet: must not be replaced.
    var isBusy: Bool {
        if isRunning || wifiCheck != nil { return true }
        if case .finished = phase { return !guideSeen }
        return false
    }

    /// Several devices in the last run: the window lists them one row each.
    var isMultiDevice: Bool { runs.count > 1 }

    var failedDeviceIDs: [String] { runs.filter(\.isFailed).map(\.deviceID) }

    /// Devices "Retry failed" runs again: failed or cancelled.
    var retryableDeviceIDs: [String] {
        runs.filter { $0.isFailed || $0.status == .cancelled }.map(\.deviceID)
    }

    var succeededCount: Int { runs.filter { $0.status == .succeeded }.count }

    /// The device being installed, with its stage.
    var currentRun: (index: Int, run: DeviceRun, stage: JobStage)? {
        for (i, run) in runs.enumerated() {
            if case .running(let stage) = run.status { return (i, run, stage) }
        }
        return nil
    }

    func toggle(_ deviceID: String) {
        selectionEdited = true
        if let i = deviceIDs.firstIndex(of: deviceID) {
            deviceIDs.remove(at: i)
        } else {
            deviceIDs.append(deviceID)
        }
    }

    func setStatus(_ status: DeviceRun.Status, for deviceID: String) {
        guard let i = runs.firstIndex(where: { $0.deviceID == deviceID }) else { return }
        runs[i].status = status
    }

    /// Starts the next queued Wi-Fi check, or ends the step when none is left.
    func nextWifiCheck() {
        if wifiQueue.isEmpty {
            wifiCheck = nil
            wifiDeviceID = nil
        } else {
            wifiDeviceID = wifiQueue.removeFirst()
            wifiCheck = WifiCheck(startedAt: Date())
        }
    }

    /// Deletes the extracted icon file (the flow is over).
    func removeAppIcon() {
        if let appIcon { try? FileManager.default.removeItem(at: appIcon) }
        appIcon = nil
    }

    /// Deletes the tweaks analysed in this window (the flow is over; those installed were copied
    /// into the library).
    func removeTweakStaging() {
        if let tweakStaging { try? FileManager.default.removeItem(at: tweakStaging) }
        tweakStaging = nil
    }

    /// Ends the current Wi-Fi check and the queued ones (the window closed).
    func skipAllWifiChecks() {
        wifiQueue = []
        nextWifiCheck()
    }
}

/// One device of an install run and where it stands.
struct DeviceRun: Identifiable, Equatable {
    enum Status: Equatable {
        case waiting
        case running(JobStage)
        case succeeded
        case failed(StepFailure)
        /// Stopped by "Cancel install" (while running, or before it started).
        case cancelled
    }

    let deviceID: String
    let name: String
    var status: Status = .waiting
    /// The device answered over Wi-Fi after its first install (or was installed over Wi-Fi).
    var wifiVerified = false
    /// iPhone Duo compatibility was asked for but the app was installed without it.
    var duoMissing = false
    /// How the iPhone Duo step went in this run, once known (nil: not asked, or not there yet).
    var duoOutcome: DuoOutcome?
    /// "Simulate signed-out iCloud" was asked for but the app was installed without it.
    var iCloudMissing = false
    /// …because the app had room for one more library only, and XSide's module got it.
    var iCloudSkippedForModule = false
    /// XSide opened the app and waits to see whether it stays up.
    var checkingLaunch = false
    /// The app crashed after the install, explained.
    var crash: CrashFinding?
    /// This install attempt (a retry is a new one): the check after it writes only into its own.
    var attempt = UUID()

    var id: String { deviceID }

    var isFailed: Bool {
        if case .failed = status { return true }
        return false
    }
}

/// What the first-install guide must say for a device.
struct FirstInstallGuide: Equatable {
    let deviceID: String
    let accountName: String
    let needsDeveloperMode: Bool
    /// XSide opened the trust page on the device itself (it said it doesn't trust the developer).
    var openedOnDevice = false
}

/// Text-field friendly mirror of `InstallOptions` (empty string = not customized).
struct OptionsDraft: Equatable {
    var name = ""
    var bundleID = ""
    var version = ""
    /// Absolute path of a newly chosen image, or the library-relative path of the remembered one.
    var iconPath: String?
    var fileSharing = false
    var iPadFullScreen = false
    var proMotion = false
    var shareKeychain = false
    var minOS = ""
    /// The app's own choice (nil: the Mac's default), see `InstallOptions.withoutXSideFeatures`.
    var withoutXSideFeatures: Bool?
    /// "Back the app's data up" (a new install starts from Settings > Données des apps' default).
    var backupData = AppModel.setting(AppModel.backupDefaultKey)
    /// Not edited here (the fiche's choice); carried so a reinstall keeps it. A new install starts
    /// from Settings > Données des apps' defaults.
    var backupCaches: Bool? = AppModel.setting(AppModel.backupCachesDefaultKey)
    var backupBeforeUpdate: Bool? = AppModel.setting(AppModel.backupBeforeUpdateDefaultKey)
    /// "Source de mise à jour" (optional): the GitHub link as typed, what to do when a release
    /// comes out, and the variant the person follows (set once the repo's files are known). The
    /// record's `updateSource` is built from these after the import (`AppModel.persistUpdateSource`).
    var updateSourceURL = ""
    var updateMode: UpdateMode = .notify
    /// Per-app check cadence chosen at install, in seconds; `nil` = follow the global default.
    var updateInterval: TimeInterval?
    /// The release tag this install corresponds to (the baseline for future update checks), chosen
    /// in the source sheet. `nil` = not set (no update detection until a baseline exists).
    var updateInstalledTag: String?
    /// The chosen release's GitHub title (e.g. « YTKACE v1.1.8 »), captured when the tag is picked in
    /// the source sheet, so the Status and the app row can show it, not just the tag.
    var updateInstalledName: String?
    var updateVariant: VariantSelector?
    /// The repo and file name `updateVariant` was derived from: the variant is only valid for that
    /// repo (`UpdateSourceSection` clears all three when the link points elsewhere).
    var updateVariantSource: GitHubSource?
    var updateVariantName: String?

    init() {}

    init(_ o: InstallOptions) {
        name = o.displayName ?? ""
        bundleID = o.customBundleID ?? ""
        version = o.version ?? ""
        iconPath = o.iconPath
        fileSharing = o.fileSharing
        iPadFullScreen = o.iPadFullScreen
        proMotion = o.proMotion
        shareKeychain = o.shareKeychain
        minOS = o.minimumOSVersion ?? ""
        withoutXSideFeatures = o.withoutXSideFeatures
        backupData = o.backupData ?? true // nil: on, for an app installed before the option
        backupCaches = o.backupCaches
        backupBeforeUpdate = o.backupBeforeUpdate
    }

    var options: InstallOptions {
        func clean(_ s: String) -> String? {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        return InstallOptions(displayName: clean(name), customBundleID: clean(bundleID), version: clean(version),
                               iconPath: iconPath, fileSharing: fileSharing, iPadFullScreen: iPadFullScreen,
                               proMotion: proMotion, minimumOSVersion: clean(minOS), shareKeychain: shareKeychain,
                               withoutXSideFeatures: withoutXSideFeatures,
                               backupData: backupData, backupCaches: backupCaches, backupBeforeUpdate: backupBeforeUpdate)
    }
}

/// A failed install attempt: the stage it stopped at and the localized message.
struct StepFailure: Equatable {
    let stage: JobStage
    let message: String
}
