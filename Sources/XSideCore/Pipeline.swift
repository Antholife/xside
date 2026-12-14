import Foundation
import os

// MARK: - Step abstractions (the concrete structs conform; tests inject fakes)

public protocol Provisioning: Sendable {
    func profile(bundleID: String, env: SigningEnvironment,
                 deviceUDIDs: [String]) async throws -> (url: URL, profile: ProvisioningProfile)
    /// `iCloud`: what a paid team asks for the app (see `ICloudPaidTeam`), nil otherwise.
    func profile(bundleID: String, env: SigningEnvironment, deviceUDIDs: [String],
                 iCloud: ICloudRequest?) async throws -> (url: URL, profile: ProvisioningProfile)
}

extension Provisioning {
    public func profile(bundleID: String, env: SigningEnvironment, deviceUDIDs: [String],
                        iCloud: ICloudRequest?) async throws -> (url: URL, profile: ProvisioningProfile) {
        try await profile(bundleID: bundleID, env: env, deviceUDIDs: deviceUDIDs)
    }
}

public protocol Resigning: Sendable {
    /// `otherBundleIDs`: the signed ids of XSide's other apps, whose own keychain groups the app
    /// must never be granted.
    func resign(ipa: URL, workDir: URL, bundleID: String, options: InstallOptions,
                iconURL: URL?, profileURL: URL, profile: ProvisioningProfile,
                identitySHA1: String, otherBundleIDs: Set<String>, facts: InstallationFacts?,
                onDuo: @Sendable (DuoOutcome?) async -> Void,
                onICloud: @Sendable () async -> Void,
                onICloudSkipped: @Sendable (ICloudOutcome) async -> Void,
                onThinning: @Sendable () async -> Void,
                onSigning: @Sendable () async -> Void,
                onTweaks: @Sendable (TweakSigningReport?) async -> Void) async throws -> URL
    /// Whether the signed `app` holds XSide's library: features asked for can still be missing
    /// when the library couldn't be added (the app is then installed as it came).
    func hasXSideLibrary(_ app: URL) -> Bool
    /// Whether the signed `app` fills an iPhone Duo's screens (see `DuoCompatibility`).
    func hasDuoCompatibility(_ app: URL) -> Bool
    /// Whether the signed `app` holds the signed-out iCloud library (see `ICloudSignedOut`).
    func hasICloudSignedOut(_ app: URL) -> Bool
    /// Whether the signed `app` holds the iPhone Duo compatibility module (apps without scenes).
    func hasDuoLegacyModule(_ app: URL) -> Bool
}

extension Resigning {
    public func hasDuoLegacyModule(_ app: URL) -> Bool { false }
    public func hasDuoCompatibility(_ app: URL) -> Bool { false }
    public func hasICloudSignedOut(_ app: URL) -> Bool { false }
}

public protocol Installing: Sendable {
    func install(app: URL, deviceID: String) async throws
    func uninstall(bundleID: String, deviceID: String) async throws
    /// Whether the app signed as `bundleID` is on the device; nil when that can't be told.
    func isInstalled(bundleID: String, deviceID: String) async -> Bool?
}

extension Installing {
    public func isInstalled(bundleID: String, deviceID: String) async -> Bool? { nil }
}

extension Provisioner: Provisioning {}
extension Resigner: Resigning {}
extension Installer: Installing {}

// MARK: - Pipeline

/// Phase reported by `SideloadPipeline.install(recordID:device:env:refresh:progress:)` as each step starts.
public enum InstallStep: Int, CaseIterable, Sendable {
    /// `welcome`: unpacking the app and adding the XSide welcome popup to it, before signing.
    /// `duo`: adding iPhone Duo compatibility, only when it was asked for.
    /// `legacy32`: removing the old 32-bit code, only when the app has some.
    /// `icloud`: adding the signed-out iCloud library, only when it was asked for.
    /// `tweaks`: injecting the device's enabled tweaks, only when it has some.
    /// `backingUp`: snapshotting the app's data on a refresh (unless off), done BEFORE the re-sign so
    /// the phone's « Données » page, written during signing, already lists it. Cheap now that a
    /// backup copies whole folders in a few devicectl calls, so it no longer stalls the refresh.
    case profile, welcome, legacy32, duo, icloud, tweaks, backingUp, signing, installing
    /// `restoring`: pushing a chosen backup into the freshly installed app's container.
    case restoring
}

/// A backup to inject into the app right after it is installed.
public struct RestoreRequest: Sendable {
    public let snapshotID: String
    public let clearContainer: Bool
    public init(snapshotID: String, clearContainer: Bool) {
        self.snapshotID = snapshotID
        self.clearContainer = clearContainer
    }
}

/// How the job's signed-out iCloud step went, from the resigner's callback.
private actor ICloudSkipBox {
    var value: ICloudOutcome?
    func set(_ outcome: ICloudOutcome) { value = outcome }
}

/// What the job's tweak step did, from the resigner's callback. The app's only once installed.
private actor TweakReportBox {
    var value: TweakSigningReport?
    func set(_ report: TweakSigningReport) { value = report }
}

/// FIFO async mutex: `run` bodies execute one at a time, in arrival order. A task already
/// cancelled, or cancelled while it waits, throws `CancellationError` without taking the lock
/// (its body never runs); a body that throws, or is cancelled while running, still hands it on.
actor AsyncLock {
    private var busy = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    func run<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await body()
    }

    /// Waiters still queued (tests).
    var waiterCount: Int { waiters.count }

    /// Tests: callers suspended until that many waiters are queued.
    private var watchers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    /// Tests: returns once at least `count` waiters are queued (no polling).
    func untilWaiting(_ count: Int) async {
        if waiters.count >= count { return }
        await withCheckedContinuation { watchers.append((count, $0)) }
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        guard busy else {
            busy = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                // Cancelled before queueing: the handler below already ran and found nothing to remove.
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append((id, continuation))
                    let ready = watchers.filter { $0.count <= waiters.count }
                    watchers.removeAll { $0.count <= waiters.count }
                    for watcher in ready { watcher.continuation.resume() }
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    /// Still queued: leaves without the lock. Already handed the lock: nothing to do, its body
    /// starts, sees the cancellation and releases the lock.
    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().continuation.resume() }
    }
}

/// Waits for `previous` to end, or throws `CancellationError` as soon as the calling task is
/// cancelled (a `Task<Void, Never>`'s `value` ignores cancellation). `previous` itself goes on.
func waitCancellably(for previous: Task<Void, Never>?) async throws {
    guard let previous else { return }
    let gate = OnceContinuation()
    try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            gate.install(continuation)
            Task {
                await previous.value
                gate.resume(with: nil)
            }
        }
    } onCancel: {
        gate.resume(with: CancellationError())
    }
}

/// A continuation resumed once, by whichever comes first; an outcome arriving before the
/// continuation is installed is kept and applied on install.
private final class OnceContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?
    /// Set once: nil inside means success.
    private var outcome: (any Error)??

    func install(_ continuation: CheckedContinuation<Void, any Error>) {
        lock.lock()
        guard let outcome else {
            self.continuation = continuation
            lock.unlock()
            return
        }
        lock.unlock()
        Self.resume(continuation, outcome)
    }

    func resume(with error: (any Error)?) {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        outcome = .some(error)
        let pending = continuation
        continuation = nil
        lock.unlock()
        if let pending { Self.resume(pending, error) }
    }

    private static func resume(_ continuation: CheckedContinuation<Void, any Error>, _ error: (any Error)?) {
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }
}

/// Provision -> resign -> install -> record. Jobs targeting the same `device.id` run one after
/// another; jobs for different devices may run concurrently, except provisioning: only one
/// provisioning (Xcode cache purge + xcodebuild) runs at a time across all jobs, since they share
/// the team's account and Xcode's profile cache. Keep one pipeline for the app's lifetime: both
/// guarantees hold only within one instance. The signing environment is given per job.
public actor SideloadPipeline {
    private static let logger = Log("pipeline")
    private let library: AppLibrary
    private let provisioner: any Provisioning
    private let resigner: any Resigning
    private let installer: any Installing
    private let workRoot: URL
    private let now: @Sendable () -> Date
    /// The Mac runs a macOS beta: failures with a release Xcode are explained as such.
    private let macIsBeta: Bool
    /// XSide-in-app settings for an installation that has none yet (new, or saved by an older
    /// XSide), stamped with the given date.
    private let inAppDefaults: @Sendable (Date) -> InAppSettings
    /// The Mac's default for apps that made no choice (`InstallOptions.withoutXSideFeatures` nil):
    /// true installs them without XSide's features. Asked at each signing.
    private let withoutXSideFeaturesByDefault: @Sendable () -> Bool
    private let provisioningLock = AsyncLock()

    /// Last queued job per device id. Read and replaced without any `await` in between, so the
    /// chain stays ordered even though the actor is reentrant. Each tail waits for the one before it
    /// and for its own job, so a job cancelled while queued never lets a later one skip ahead.
    private var tails: [String: (token: UUID, task: Task<Void, Never>)] = [:]

    /// Snapshots an app's data after a successful refresh; nil: no snapshots.
    private let backup: (any DataBackingUp)?
    /// How many snapshots to keep per app and device (the user's setting), asked at each snapshot.
    private let retention: @Sendable () -> Int

    public init(library: AppLibrary, provisioner: any Provisioning, resigner: any Resigning,
                installer: any Installing, workRoot: URL,
                now: @escaping @Sendable () -> Date, macIsBeta: Bool = false,
                inAppDefaults: @escaping @Sendable (Date) -> InAppSettings = { InAppSettings.defaults(reminder: true, at: $0) },
                withoutXSideFeaturesByDefault: @escaping @Sendable () -> Bool = { false },
                backup: (any DataBackingUp)? = nil,
                retention: @escaping @Sendable () -> Int = { 3 }) {
        self.backup = backup
        self.retention = retention
        self.inAppDefaults = inAppDefaults
        self.withoutXSideFeaturesByDefault = withoutXSideFeaturesByDefault
        self.library = library
        self.provisioner = provisioner
        self.resigner = resigner
        self.installer = installer
        self.workRoot = workRoot
        self.now = now
        self.macIsBeta = macIsBeta
    }

    /// `progress` is awaited as each step starts (profile, signing, installing), in that order.
    /// `.profile` fires once the provisioning lock is held, not while waiting for it.
    /// `refresh`: renews the device's installation with the bundle id it was signed with (another
    /// device may have been reinstalled with a new custom id since); otherwise the record's
    /// current `signedBundleID` is used.
    /// `environment` is asked once the job holds the provisioning lock: a job queued behind others
    /// signs with the identity current when it actually runs. When it throws (the environment
    /// broke meanwhile), the job fails with that error and nothing is recorded on the row.
    /// Cancelling the calling task cancels the job at once, wherever it is: its running subprocess
    /// is stopped, and a wait for the provisioning lock or for the device's previous job ends
    /// (that job goes on, and jobs queued later still wait for it). It throws `CancellationError`
    /// and records nothing, so an existing installation is left exactly as it was.
    /// `inApp`: step ③ of the install window. A new installation takes all its values; an
    /// existing one only the fields the user touched (see `InAppSettings.adopting`), recorded as
    /// a Mac edit when that changes something. nil keeps its own (or the Mac defaults).
    /// `duoCompatibility`: the iPhone Duo option for this device, remembered on the installation;
    /// nil keeps the installation's own choice (off for a new one). When it applies, `.duo` is a
    /// step of its own and `duoOutcome` tells how it went as soon as it's known.
    /// `iCloudSignedOut`: "Simulate signed-out iCloud" for this device, the same way (`.icloud`).
    /// `tweaks`: this device's tweak list, remembered on the installation; nil keeps its own (for
    /// a first install, the one chosen before it, `AppRecord.pendingTweakUses`). Its enabled
    /// tweaks of the app's pool are injected (`.tweaks`, a step only when there is one), and
    /// what each one got is recorded once the app is on the device. Never any network: a tweak
    /// whose stored files are gone is skipped as failed, and the install goes on.
    public func install(recordID: UUID, device: Device,
                        environment: @escaping @Sendable () async throws -> SigningEnvironment,
                        refresh: Bool = false, inApp: InAppDraft? = nil, duoCompatibility: Bool? = nil,
                        iCloudSignedOut: Bool? = nil, tweaks: [TweakUse]? = nil,
                        progress: @escaping @Sendable (InstallStep) async -> Void = { _ in },
                        duoOutcome: @escaping @Sendable (DuoOutcome) async -> Void = { _ in },
                        restore: RestoreRequest? = nil,
                        installedRelease: InstalledRelease? = nil,
                        dataBackedUp: @escaping @Sendable (Bool) async -> Void = { _ in }) async throws -> Installation {
        let previous = tails[device.id]?.task
        let token = UUID()
        let job = Task<Installation, Error> {
            try await waitCancellably(for: previous)
            try Task.checkCancellation()
            return try await self.perform(recordID: recordID, device: device, environment: environment,
                                          refresh: refresh, inApp: inApp, duo: duoCompatibility,
                                          iCloud: iCloudSignedOut, tweaks: tweaks, progress: progress,
                                          duoOutcome: duoOutcome, restore: restore,
                                          installedRelease: installedRelease,
                                          dataBackedUp: dataBackedUp)
        }
        // The chain waits for the previous job too: one cancelled while queued ends at once, and a
        // job queued after it must still wait for the one running.
        tails[device.id] = (token, Task {
            await previous?.value
            _ = try? await job.value
            self.chainEnded(device.id, token: token)
        })
        return try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            job.cancel()
        }
    }

    /// The tail queued with `token` is done, and so is everything before it: forgotten unless a
    /// later job took its place. Not when the caller returns: a job cancelled while queued
    /// returns early, and the jobs before it may still run.
    private func chainEnded(_ deviceID: String, token: UUID) {
        if tails[deviceID]?.token == token { tails[deviceID] = nil }
    }

    /// Removes the record's app from the device, then its installation from the library (the
    /// record itself stays, even with no installation left: see `AppLibrary.removeIfEmpty`).
    /// Queued on the device's chain like an install, so it never overlaps a job on that device;
    /// no provisioning, so the provisioning lock isn't taken. The app removed is the one the
    /// device was signed with. `developerDir` is asked once the job runs, like an install's
    /// environment: nil leaves `DEVELOPER_DIR` to the runner. Throws `recordNotFound` when the
    /// installation is gone (removed meanwhile); on failure the library is left untouched.
    public func uninstall(recordID: UUID, deviceID: String,
                          developerDir: @escaping @Sendable () async -> URL?,
                          deleteBackups: Bool = false) async throws {
        let previous = tails[deviceID]?.task
        let token = UUID()
        let job = Task<Void, Error> {
            try await waitCancellably(for: previous)
            try Task.checkCancellation()
            try await self.performUninstall(recordID: recordID, deviceID: deviceID, developerDir: developerDir,
                                            deleteBackups: deleteBackups)
        }
        tails[deviceID] = (token, Task {
            await previous?.value
            _ = try? await job.value
            self.chainEnded(deviceID, token: token)
        })
        try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            job.cancel()
        }
    }

    private nonisolated func performUninstall(recordID: UUID, deviceID: String,
                                              developerDir: @Sendable () async -> URL?,
                                              deleteBackups: Bool) async throws {
        guard let record = await library.records().first(where: { $0.id == recordID }),
              let installation = record.installations.first(where: { $0.deviceID == deviceID }) else {
            throw XSideError.recordNotFound
        }
        let bundleID = installation.signedBundleID ?? record.signedBundleID
        Self.logger.notice("uninstall \(bundleID) from \(deviceID)")
        if let dir = await developerDir() {
            try await CommandEnvironment.withDeveloperDir(dir) { [installer] in
                try await installer.uninstall(bundleID: bundleID, deviceID: deviceID)
            }
        } else {
            try await installer.uninstall(bundleID: bundleID, deviceID: deviceID)
        }
        // Still on the device's chain: a job queued behind sees the installation gone. A record
        // deleted meanwhile has nothing left to forget.
        do {
            try await library.removeInstallation(recordID: recordID, deviceID: deviceID)
        } catch XSideError.recordNotFound {}
        // The caller's choice (a final backup, if wanted, was its job, before this call).
        if deleteBackups, let backup {
            await backup.deleteBackups(signedBundleID: bundleID, deviceID: deviceID)
        }
    }

    /// A fixed environment (tests, callers that just probed).
    public func install(recordID: UUID, device: Device, env: SigningEnvironment, refresh: Bool = false,
                        inApp: InAppDraft? = nil, duoCompatibility: Bool? = nil, iCloudSignedOut: Bool? = nil,
                        tweaks: [TweakUse]? = nil,
                        progress: @escaping @Sendable (InstallStep) async -> Void = { _ in },
                        duoOutcome: @escaping @Sendable (DuoOutcome) async -> Void = { _ in },
                        restore: RestoreRequest? = nil,
                        installedRelease: InstalledRelease? = nil,
                        dataBackedUp: @escaping @Sendable (Bool) async -> Void = { _ in }) async throws -> Installation {
        try await install(recordID: recordID, device: device, environment: { env }, refresh: refresh, inApp: inApp,
                          duoCompatibility: duoCompatibility, iCloudSignedOut: iCloudSignedOut, tweaks: tweaks,
                          progress: progress,
                          duoOutcome: duoOutcome, restore: restore, installedRelease: installedRelease,
                          dataBackedUp: dataBackedUp)
    }

    /// Thrown inside the provisioning lock when `environment` fails, to tell it from a job failure.
    private struct EnvironmentUnavailable: Error { let underlying: any Error }

    /// The device's tweak list for this job (ordered as the pool, ids not in it dropped) and the
    /// items its enabled ones make, with their stored folders.
    private nonisolated func tweakJob(_ asked: [TweakUse]?, record: AppRecord, previous: Installation?,
                                      device: Device) -> (uses: [TweakUse]?, job: TweakJob?) {
        let pool = record.tweaks ?? []
        guard let chosen = asked ?? previous?.tweaks ?? (previous == nil ? record.pendingTweakUses?[device.id] : nil) else {
            return (nil, nil)
        }
        let uses = AppLibrary.ordered(chosen, pool: pool)
        let byID = Dictionary(pool.map { ($0.id, $0) }) { a, _ in a }
        let items = uses.filter(\.enabled).compactMap { use in
            byID[use.id].map {
                TweakSigningItem(package: $0, directory: library.tweakDirectory(recordID: record.id, id: $0.id).path,
                                 force: use.force == true)
            }
        }
        return (uses.isEmpty ? nil : uses, items.isEmpty ? nil : TweakJob(items: items, deviceOS: device.osVersion))
    }

    /// Holds the job's tweaks (`AppLibrary.reserveTweaks`) for as long as it runs, whichever way
    /// it ends, so removing one meanwhile never deletes files the signing is copying.
    private nonisolated func perform(recordID: UUID, device: Device,
                                     environment: @escaping @Sendable () async throws -> SigningEnvironment,
                                     refresh: Bool, inApp draft: InAppDraft?, duo: Bool?, iCloud: Bool?,
                                     tweaks asked: [TweakUse]?,
                                     progress: @escaping @Sendable (InstallStep) async -> Void,
                                     duoOutcome: @escaping @Sendable (DuoOutcome) async -> Void,
                                     restore: RestoreRequest?,
                                     installedRelease: InstalledRelease?,
                                     dataBackedUp: @escaping @Sendable (Bool) async -> Void) async throws -> Installation {
        guard let record = await library.records().first(where: { $0.id == recordID }) else {
            throw XSideError.recordNotFound
        }
        let previous = record.installations.first { $0.deviceID == device.id }
        let tweaks = tweakJob(asked, record: record, previous: previous, device: device)
        let held = (tweaks.uses ?? []).map(\.id)
        await library.reserveTweaks(held, recordID: recordID)
        do {
            let installation = try await perform(record: record, previous: previous, device: device,
                                                 environment: environment, refresh: refresh, inApp: draft, duo: duo,
                                                 iCloud: iCloud, tweaks: tweaks, progress: progress, duoOutcome: duoOutcome,
                                                 restore: restore, installedRelease: installedRelease,
                                                 dataBackedUp: dataBackedUp)
            await library.releaseTweaks(held, recordID: recordID)
            return installation
        } catch {
            await library.releaseTweaks(held, recordID: recordID)
            throw error
        }
    }

    private nonisolated func perform(record: AppRecord, previous: Installation?, device: Device,
                                     environment: @escaping @Sendable () async throws -> SigningEnvironment,
                                     refresh: Bool, inApp draft: InAppDraft?, duo: Bool?, iCloud: Bool?,
                                     tweaks: (uses: [TweakUse]?, job: TweakJob?),
                                     progress: @escaping @Sendable (InstallStep) async -> Void,
                                     duoOutcome: @escaping @Sendable (DuoOutcome) async -> Void,
                                     restore: RestoreRequest?,
                                     installedRelease: InstalledRelease?,
                                     dataBackedUp: @escaping @Sendable (Bool) async -> Void) async throws -> Installation {
        let recordID = record.id
        // The release this signing installs: the update's, if the stored IPA is still its version;
        // else the stored IPA's own (another device's update replaced it) when this device isn't on it.
        let updateApplies = installedRelease?.matches(version: record.version) == true
        let installedRelease: InstalledRelease? = installedRelease != nil ? (updateApplies ? installedRelease : nil)
            : record.ipaRelease.flatMap { $0.matches(version: record.version) && $0.tag != previous?.installedTag ? $0 : nil }
        let previousBundleID = previous.map { $0.signedBundleID ?? record.signedBundleID }
        let bundleID = refresh ? previousBundleID ?? record.signedBundleID : record.signedBundleID

        let what = "\(refresh ? "refresh" : "install") \(record.originalBundleID) as \(bundleID) on \(device.id)"
        Self.logger.notice("\(what): started (iOS \(device.osVersion ?? "?"), \(device.transport.rawValue))")
        let fm = FileManager.default
        let workDir = workRoot.appendingPathComponent("job-\(UUID().uuidString)", isDirectory: true)
        var profileURL: URL?
        var env: SigningEnvironment?
        defer {
            try? fm.removeItem(at: workDir)
            if let profileURL { try? fm.removeItem(at: profileURL) }
        }

        do {
            // Inside the `do` so the failure is recorded (`lastAttempt` drives the retry delay).
            guard let udid = device.udid else { throw XSideError.deviceUnavailable }
            let ipa = try resolve(record.ipaPath)
            let icon = try record.options.iconPath.flatMap { $0.isEmpty ? nil : try resolve($0) }
            try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
            let others = await library.records().filter { $0.id != recordID }
                .reduce(into: Set<String>()) { ids, other in
                    ids.insert(other.signedBundleID)
                    for i in other.installations { if let id = i.signedBundleID { ids.insert(id) } }
                }

            // Reported once the lock is held: a job queued behind another provisioning is still waiting.
            let (current, provisioned, paidICloud) = try await provisioningLock.run { [provisioner, installer, library] in
                try Task.checkCancellation()
                let current: SigningEnvironment
                do { current = try await environment() } catch { throw EnvironmentUnavailable(underlying: error) }
                // Deleted from the device (home screen): a refresh would put it back. Checked before
                // any profile, so no App ID is spent, with the job's Xcode. Only a sure "not there" counts.
                if refresh, previous != nil,
                   await CommandEnvironment.withDeveloperDir(current.developerDir, {
                       await installer.isInstalled(bundleID: bundleID, deviceID: device.id)
                   }) == false {
                    Self.logger.notice("\(what): no longer on the device, forgotten there")
                    _ = try? await library.removeInstallation(recordID: recordID, deviceID: device.id)
                    throw XSideError.appRemovedFromDevice
                }
                await progress(.profile)
                Self.logger.info("\(what): provisioning with \(current.developerDir.path)")
                // A paid team keeps the app's iCloud; a free one (or one Xcode doesn't say) never asks.
                let paidICloud = current.isPaidTeam
                    ? ICloudPaidTeam.request(app: record.icloud, originalBundleID: record.originalBundleID,
                                             bundleID: bundleID, teamID: current.teamID, otherBundleIDs: others)
                    : nil
                if current.isPaidTeam {
                    Self.logger.notice("\(what): paid team, \(paidICloud.map { "iCloud asked: \($0.summary)" } ?? "no iCloud to keep")")
                }
                let provisioned = try await CommandEnvironment.withDeveloperDir(current.developerDir) {
                    try await provisioner.profile(bundleID: bundleID, env: current, deviceUDIDs: [udid], iCloud: paidICloud)
                }
                return (current, provisioned, paidICloud)
            }
            env = current
            profileURL = provisioned.url
            Self.logger.info("\(what): profile \(provisioned.profile.uuid) until \(provisioned.profile.expirationDate.formatted(.iso8601))")
            // A refresh must push the expiry forward; otherwise Xcode reused the cached profile and
            // reinstalling would only reset the 7 days we don't actually have. A new bundle id is a
            // new App ID, unrelated to the previous expiry. With a new certificate, the same
            // still-valid profile may come back (it already lists that certificate): re-signing
            // is the point then, not the expiry.
            let certificateChanged = previous?.signingIdentitySHA1.map {
                $0.uppercased() != current.identitySHA1.uppercased()
            } ?? false
            if let previous, previousBundleID == bundleID, !certificateChanged,
               provisioned.profile.expirationDate <= previous.expiresAt {
                throw XSideError.profileNotRenewed
            }
            await progress(.welcome)
            Self.logger.info("\(what): adding the welcome popup")
            // Per device: this job's choice, else the installation's. Computed before the facts so
            // the phone's « Compatibilité » page is seeded with what this signing actually applies.
            let duoAsked = duo ?? (previous?.duoCompatibility == true)
            let iCloudAsked = iCloud ?? (previous?.iCloudSignedOut == true)
            // The snapshots the phone's « Données » page lists (read-only; a fetch that fails is just
            // On a refresh, snapshot the data NOW, before the re-sign, so the phone's « Données »
            // page (written during this signing) already counts and lists it (Anthony: « on save
            // AVANT le refresh »). A refresh keeps the data, so the copy is the same as after the
            // re-sign; its failure never fails the refresh. Fast now: whole folders, not file by file.
            // Per device now: this device's own « Sauvegarder les données » (its inApp), falling back
            // to the app default for an installation with no inApp yet (older state).
            let deviceBacksUp = previous?.inApp?.backupData.value ?? (record.options.backupData != false)
            let deviceCaches = previous?.inApp?.backupCaches.value ?? (record.options.backupCaches != false)
            if refresh, previous != nil, deviceBacksUp, let backup {
                await progress(.backingUp)
                do {
                    let snapshot = try await backup.backUp(signedBundleID: bundleID, deviceID: device.id, deviceName: device.name,
                                                appVersion: record.version, includeCaches: deviceCaches,
                                                cycleStartedAt: previous.flatMap { $0.firstInstalledAt ?? $0.installedAt },
                                                retention: retention(), onlyIfChanged: true,
                                                progress: { done, total, bytes, bytesTotal in
                        if let f = BackupProgress.fraction(filesDone: done, filesTotal: total, bytesDone: bytes, bytesTotal: bytesTotal) {
                            StepProgress.report?(f)
                        }
                    })
                    if snapshot != nil { await dataBackedUp(true) }
                } catch {
                    Self.logger.error("\(what): data backup failed: \(String(describing: type(of: error)))")
                }
            }
            // The snapshots the phone's « Données » page lists (read-only; a fetch that fails is just
            // an empty list, never a signing failure) — now including the one just made above.
            let existingBackups = await backup?.list(signedBundleID: bundleID, deviceID: device.id) ?? []
            let facts = signingFacts(recordID: recordID, deviceID: device.id, previous: previous, draft: draft,
                                     appVersion: record.options.version ?? record.version,
                                     updateSource: record.updateSource, duo: duoAsked, iCloud: iCloudAsked,
                                     backupData: record.options.backupData != false,
                                     backupCaches: record.options.backupCaches != false,
                                     backupBeforeUpdate: record.options.backupBeforeUpdate ?? true,
                                     backups: existingBackups, installedRelease: installedRelease, at: now())
            var options = record.options
            // Off for this device only (a crash's fix) wins over the app's choice.
            options.withoutXSideFeatures = previous?.withoutXSideFeaturesHere == true
                || options.resolvedWithoutXSideFeatures(default: withoutXSideFeaturesByDefault())
            options.duoCompatibility = duoAsked
            options.iCloudSignedOut = iCloudAsked
            options.paidTeamICloud = paidICloud
            let iCloudSkip = ICloudSkipBox()
            // Per device too: this device's enabled tweaks only.
            options.tweaks = tweaks.job
            let tweakReport = TweakReportBox()
            // The job's tools all use the Xcode of the environment it started with.
            let app = try await CommandEnvironment.withDeveloperDir(current.developerDir) { [resigner] in
                try await resigner.resign(
                    ipa: ipa, workDir: workDir, bundleID: bundleID, options: options,
                    iconURL: icon, profileURL: provisioned.url, profile: provisioned.profile,
                    identitySHA1: current.identitySHA1, otherBundleIDs: others, facts: facts,
                    onDuo: { outcome in
                        if let outcome {
                            await duoOutcome(outcome)
                        } else {
                            await progress(.duo)
                            Self.logger.info("\(what): adding iPhone Duo compatibility")
                        }
                    },
                    onICloud: {
                        await progress(.icloud)
                        Self.logger.info("\(what): adding signed-out iCloud")
                    },
                    onICloudSkipped: { outcome in
                        await iCloudSkip.set(outcome)
                        Self.logger.notice("\(what): signed-out iCloud not added (\(outcome.rawValue))")
                    },
                    onThinning: {
                        await progress(.legacy32)
                        Self.logger.info("\(what): removing 32-bit slices")
                    },
                    onSigning: {
                        await progress(.signing)
                        Self.logger.info("\(what): signing")
                    },
                    onTweaks: { report in
                        if let report {
                            await tweakReport.set(report)
                        } else {
                            await progress(.tweaks)
                            Self.logger.info("\(what): adding \(tweaks.job?.items.count ?? 0) tweak(s)")
                        }
                    })
            }
            // The process name crash logs go by, for records imported before XSide kept it.
            if record.executable == nil, let executable = try? IPAInspector.info(of: app).executable {
                _ = try? await library.setExecutable(executable, recordID: recordID)
            }
            await progress(.installing)
            Self.logger.info("\(what): installing")
            try await CommandEnvironment.withDeveloperDir(current.developerDir) { [installer] in
                try await installer.install(app: app, deviceID: device.id)
            }

            // A restore the person asked for. The app is already installed, so a failure must not undo
            // the install (a first install would be left unrecorded): it is kept as the installation's
            // lastErrorKey, which the UI shows, instead of throwing.
            var restoreErrorKey: String?
            if let restore, let backup {
                await progress(.restoring)
                Self.logger.info("\(what): restoring a backup")
                do {
                    try await CommandEnvironment.withDeveloperDir(current.developerDir) {
                        _ = try await backup.restore(snapshotID: restore.snapshotID, toSignedBundleID: bundleID,
                                                     deviceID: device.id, executable: record.executable ?? "",
                                                     clear: restore.clearContainer)
                    }
                } catch where error is CancellationError || Task.isCancelled {
                    throw CancellationError()
                } catch {
                    Self.logger.error("\(what): restore failed: \(String(describing: type(of: error)))")
                    restoreErrorKey = (error as? XSideError)?.key ?? "restoreFailed"
                }
            }

            let skippedICloud = await iCloudSkip.value
            // Only now: had the install failed, the app on the device would have the previous ones.
            let report = tweaks.job == nil ? nil : await tweakReport.value
            let askedTweaks = tweaks.job?.items.map(\.package.id)
            let forcedTweaks = tweaks.job?.items.filter(\.force).map(\.package.id)
            let date = now()
            // The secret written into the app becomes the installation's only now: had the install
            // failed, the app still on the device would hold the previous one, which is kept.
            let signed = Installation(deviceID: device.id, installedAt: date,
                                      expiresAt: provisioned.profile.expirationDate,
                                      lastAttempt: date, lastErrorKey: restoreErrorKey, signedBundleID: bundleID,
                                      signingIdentitySHA1: current.identitySHA1, teamID: current.teamID,
                                      appVersion: facts.appVersion, inApp: facts.inApp,
                                      firstInstalledAt: facts.firstInstalledAt,
                                      lastRefreshOutcome: facts.lastRefreshOutcome,
                                      channelSecret: facts.channelSecret, lastCheckIn: facts.lastCheckIn,
                                      lastMacEdit: facts.macEdited ? facts.signedAt : nil,
                                      // What the app got, not only what was asked (final review minor 4).
                                      withoutXSideFeatures: options.withoutXSideFeatures == true
                                          || !resigner.hasXSideLibrary(app) ? true : nil,
                                      duoCompatibility: duoAsked ? true : nil,
                                      duoCompatibilityMissing: duoAsked && !resigner.hasDuoCompatibility(app) ? true : nil,
                                      // Kept when devicectl doesn't say what the device is.
                                      onDuo: device.isDuo(remembered: previous?.onDuo) ? true : nil,
                                      iCloudSignedOut: iCloudAsked ? true : nil,
                                      iCloudSignedOutMissing: iCloudAsked && !resigner.hasICloudSignedOut(app) ? true : nil,
                                      iCloudSignedOutSkippedForModule: iCloudAsked && !resigner.hasICloudSignedOut(app)
                                          && skippedICloud == .noRoomBesideModule ? true : nil,
                                      duoLegacyModule: duoAsked && resigner.hasDuoLegacyModule(app) ? true : nil,
                                      withoutXSideFeaturesHere: previous?.withoutXSideFeaturesHere,
                                      signedChoices: SigningChoices(withoutXSideFeatures: options.withoutXSideFeatures == true,
                                                                    duoCompatibility: duoAsked, iCloudSignedOut: iCloudAsked,
                                                                    tweaks: askedTweaks,
                                                                    forcedTweaks: forcedTweaks?.isEmpty == false ? forcedTweaks : nil),
                                      tweaks: tweaks.uses,
                                      tweakResults: report.flatMap { $0.results.isEmpty ? nil : $0.results },
                                      embeddedDependencies: report.flatMap { $0.embedded.isEmpty ? nil : $0.embedded },
                                      // Kept until the next signing: a crash names them even once replaced.
                                      injectedTweaks: report.flatMap { $0.injected.isEmpty ? nil : $0.injected },
                                      tweakSupportImages: report.flatMap { $0.supportImages.isEmpty ? nil : $0.supportImages })
            // An update's release is this device's baseline from the moment it's signed: recorded here,
            // not only by `markInstalled` afterwards, so no check in between still offers it. nil (a
            // refresh, a first install) leaves it to `keepingChannelState`, which keeps the current one.
            var signedWithRelease = signed
            if let installedRelease {
                signedWithRelease.installedTag = installedRelease.tag
                // Never nil here, or `keepingChannelState` would keep the previous release's name.
                signedWithRelease.installedName = installedRelease.name ?? installedRelease.tag
                signedWithRelease.installedTrigger = installedRelease.trigger
            }
            // Choices the person changed while this job ran stay for the next signing.
            var installation = try await library.recordSigning(signedWithRelease, for: recordID, requireExisting: previous != nil,
                                                               startedFrom: record.signingSnapshot(deviceID: device.id))
            if let installedRelease {
                // A new release with no trigger known: the previous one's trigger would mislead the
                // next check (`recordSigning` keeps a nil one).
                if installedRelease.trigger == nil, previous?.installedTag != installedRelease.tag {
                    try await library.clearInstalledTrigger(recordID: recordID, deviceID: device.id)
                    installation.installedTrigger = nil
                }
                if updateApplies { try await library.setIPARelease(installedRelease, for: recordID, ifVersion: record.version) }
            }
            Self.logger.notice("\(what): done, expires \(installation.expiresAt.formatted(.iso8601))")
            return installation
        } catch let unavailable as EnvironmentUnavailable {
            // Not this row's failure: no attempt recorded, so the refresh runs once it's fixed.
            Self.logger.error("\(what): environment unavailable: \(unavailable.underlying)")
            throw unavailable.underlying
        } catch XSideError.appRemovedFromDevice {
            throw XSideError.appRemovedFromDevice // nothing to record: the installation is gone
        } catch where error is CancellationError || Task.isCancelled {
            // Stopped by the user (or the app): not a failure of the row. Nothing is recorded, so
            // no error is shown and no retry delay applies; the installation stays as it was.
            Self.logger.notice("\(what): cancelled")
            throw CancellationError()
        } catch {
            let developerDir = env?.developerDir
            let releaseXcode = developerDir.flatMap(XcodeCompat.xcodeVersion).map { !$0.isBeta } ?? false
            let explained = XcodeCompat.explain(error, deviceOS: device.osVersion,
                                                sdkVersion: developerDir.flatMap(XcodeCompat.iOSSDKVersion),
                                                macBetaWithReleaseXcode: macIsBeta && releaseXcode)
            Self.logger.error("\(what): failed: \(error)")
            if let replaced = explained as? XSideError, replaced != error as? XSideError {
                // The likely cause is shown; keep the actual failure for diagnosis.
                Self.logger.error("""
                    \(replaced.key) (device iOS \(device.osVersion ?? "?")) \
                    explains: \(String(describing: error))
                    """)
            }
            if previous != nil {
                // On the installation as stored now: a pause or check-in during the job stays.
                try? await library.recordFailure(errorKey: (explained as? XSideError)?.key ?? "unknown", at: now(),
                                                 recordID: recordID, deviceID: device.id)
            }
            throw explained
        }
    }

    /// What this signing writes into the app: a new channel secret (each signing rotates it), the
    /// installation's settings (seeded for a new or older installation; automatic refresh on,
    /// since the result is never paused), its first install date (set once) and this signing's
    /// outcome.
    private nonisolated func signingFacts(recordID: UUID, deviceID: String, previous: Installation?,
                                          draft: InAppDraft?, appVersion: String?, updateSource: UpdateSource?,
                                          duo: Bool, iCloud: Bool, backupData: Bool, backupCaches: Bool,
                                          backupBeforeUpdate: Bool, backups: [BackupSnapshot],
                                          installedRelease: InstalledRelease? = nil, at date: Date) -> InstallationFacts {
        var inApp = previous?.inApp ?? inAppDefaults(date)
        var macEdited = false
        if let draft {
            let base = inApp
            // A device getting the app takes what the window showed; one that has it, what was changed.
            let fields = previous?.inApp == nil ? Set(InAppField.allCases) : draft.touched
            inApp = inApp.adopting(draft.settings, fields: fields, at: date, by: .mac)
            macEdited = previous?.inApp != nil && inApp != base
        }
        if !inApp.autoRefresh.value { inApp = inApp.setting(\.autoRefresh, to: true, at: date, by: .mac) }
        // The update mode and frequency belong to the app's source (shared by every device), so they
        // are always seeded from it here, stamped by the Mac: a phone's later change wins, the Mac's
        // own change (which re-stamps the installations, see Library.setUpdateSource) wins over a
        // stale phone value. An app with no source keeps « notify » / « global » (inert).
        // Re-stamp a seeded field only when its value actually changes, so two identical signings
        // produce identical settings (an unchanged value keeps its earlier stamp).
        func seed<V: Equatable>(_ keyPath: WritableKeyPath<InAppSettings, Field<V>>, _ value: V) {
            if inApp[keyPath: keyPath].value != value { inApp = inApp.setting(keyPath, to: value, at: date, by: .mac) }
        }
        // Update mode/frequency and the data/backup options are PER DEVICE: seed them from the shared
        // app-level defaults only on a FRESH install (no previous installation). On a refresh the
        // device's own values are kept, so a change made on one device isn't overwritten here (Anthony).
        if previous == nil {
            if let source = updateSource {
                seed(\.updateMode, source.mode)
                seed(\.updateFrequency, UpdateFrequency.from(source.checkInterval))
            }
            seed(\.backupData, backupData)
            seed(\.backupCaches, backupCaches)
            seed(\.backupBeforeUpdate, backupBeforeUpdate)
        }
        // Compatibility is a per-device install option, applied at the next signing: seed the phone's
        // « Compatibilité » page with what this signing applies.
        seed(\.duoCompatibility, duo)
        seed(\.iCloudSignedOut, iCloud)
        var facts = InstallationFacts(
            installationID: ChannelEnvelope.installationID(recordID: recordID, deviceID: deviceID),
            channelSecret: ChannelEnvelope.newSecret(), inApp: inApp,
            // Saved by an older XSide: the earliest date it is known to have been there.
            firstInstalledAt: previous.map { $0.firstInstalledAt ?? $0.installedAt } ?? date,
            appVersion: appVersion,
            lastRefreshOutcome: RefreshOutcome(at: date, succeeded: true),
            lastCheckIn: previous?.lastCheckIn, signedAt: date, updateSource: updateSource, backups: backups,
            // The device's own baseline, shown in the phone's Status instead of the source's shared
            // value: the release this update installs, else the previous one (a refresh re-signs it).
            installedTag: installedRelease?.tag ?? previous?.installedTag,
            installedName: installedRelease.map { $0.name ?? $0.tag } ?? previous?.installedName)
        facts.macEdited = macEdited
        return facts
    }

    /// Resolves a library-relative path, refusing anything that escapes the library root.
    private nonisolated func resolve(_ relative: String) throws -> URL {
        let root = library.root.standardizedFileURL
        let url = root.appendingPathComponent(relative).standardizedFileURL
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard url.path.hasPrefix(rootPath) else {
            throw XSideError.invalidIPA("Path outside the library: \(relative)")
        }
        return url
    }
}
