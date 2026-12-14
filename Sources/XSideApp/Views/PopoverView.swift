import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XSideCore

/// Root of the menu-bar popover. Re-created on language change so every `L()` text refreshes.
struct PopoverView: View {
    let model: AppModel
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system.rawValue

    var body: some View {
        PopoverContent(model: model)
            .id(language)
            .appToast(model)
    }
}

private struct PopoverContent: View {
    @AppStorage(BackgroundEngine.pausedUntilKey) private var pausedUntil = 0.0
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    /// Closes the popover: every action that leads elsewhere (window, web page) does.
    @Environment(\.closePopover) private var dismiss
    @Environment(\.reopenPopover) private var reopen
    @Environment(\.openSettings) private var openSettings
    @AppStorage(JourneyStep.completedKey) private var journeyCompleted = false
    @State private var isDropTargeted = false

    var body: some View {
        if !journeyCompleted {
            setupBody
        } else {
            mainBody
        }
    }

    /// Until setup is done: only the setup card and the minimal footer.
    private var setupBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            SetupCard {
                dismiss()
                openWindow.presentJourney(model)
            }
            PopoverFooter(model: model, appIDsRemaining: nil, showsSettings: false)
        }
        .padding(12)
        .frame(width: PanelBubble.panelWidth)
        .coordinateSpace(.named(PanelBubble.space))
        .background(PopoverTint())
    }

    private var mainBody: some View {
        // Built once per render: the tiles and the list both read it.
        let groups = model.deviceGroups
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(model.environmentProblems, id: \.key) { error in
                EnvironmentBanner(error: error, onOpen: { model.settingsPane = .signing; dismiss() }, onRecheck: model.recheckEnvironment,
                                  isChecking: model.isProbing)
            }
            if model.macBetaWithReleaseXcode { MacBetaBanner { dismiss() } }
            if let version = model.updater.availableVersion {
                UpdateBanner(version: version) {
                    dismiss()
                    model.updater.checkNow() // Sparkle's window, in front: install and relaunch
                }
            }
            if let issue = model.library.loadIssue, !model.libraryIssueDismissed {
                LibraryIssueBanner(issue: issue, onDismiss: model.dismissLibraryIssue)
            }
            // Re-read every 30 s: the pause ends by itself.
            TimelineView(.periodic(from: .now, by: 30)) { context in
                if let until = RefreshPause.until(pausedUntil, now: context.date) {
                    PausedBanner(until: until) { setPause(nil) }
                }
            }
            ForEach(model.unpairedDevices) { device in
                PairPrompt(device: device, isPairing: model.pairing.contains(device.id),
                           error: model.pairErrors[device.id]) { model.pair(device) }
            }
            if let flow = model.install, InstallProgressCard.isShown(for: flow, in: model) {
                // The run lives in the model: the window shows it where it is.
                InstallProgressCard(model: model, flow: flow) {
                    dismiss()
                    openWindow(id: InstallWindow.id)
                    NSApp.activate()
                }
            } else {
                actionTiles(refreshable: groups.flatMap(\.apps).filter(model.canRefresh).count)
            }
            PopoverDivider()
            devices(groups)
            PopoverFooter(model: model, appIDsRemaining: model.appIDsRemaining, appIDReleases: model.appIDReleases)
        }
        .padding(12)
        .frame(width: PanelBubble.panelWidth)
        .coordinateSpace(.named(PanelBubble.space))
        .background(PopoverTint())
        .overlay { if isDropTargeted { DropHighlight() } }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: AppDelegate.isIPA) else { return false }
            dismiss()
            openWindow.presentInstall(url, model: model)
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    /// Install an app, refresh them all.
    private func actionTiles(refreshable: Int) -> some View {
        HStack(spacing: 8) {
            Button {
                // Close the popover first: the file picker opens on its own, not over it. Active
                // now, while the click counts (see `chooseIPA`).
                NSApp.activate(ignoringOtherApps: true)
                dismiss()
                DispatchQueue.main.async {
                    if let url = chooseIPA() { openWindow.presentInstall(url, model: model) }
                }
            } label: {
                ActionTileLabel(symbol: "arrow.down.app.fill", title: L("popover.tile.install"))
            }
            .buttonStyle(ActionTileStyle(prominent: true))
            Button(action: model.refreshAll) {
                ActionTileLabel(symbol: "arrow.triangle.2.circlepath", title: L("popover.tile.refreshAll"))
            }
            .buttonStyle(ActionTileStyle(prominent: false))
            .disabled(refreshable == 0)
            // Says why it's off, or how many it refreshes (system tooltips don't show in a popover).
            .hoverBubble(refreshable == 0 ? L("popover.tile.refreshAll.none") : L("popover.tile.refreshAll.help", refreshable),
                         alignment: .trailing, below: true)
            // Pause the automatic refreshes (or resume them). The popover re-renders when it opens.
            if RefreshPause.until(pausedUntil) != nil {
                Button { setPause(nil) } label: {
                    ActionTileLabel(symbol: "play.fill", title: L("settings.pause.resume"))
                }
                .buttonStyle(ActionTileStyle(prominent: false))
            } else {
                Menu {
                    RefreshPause.choices { setPause($0) }
                } label: {
                    ActionTileLabel(symbol: "pause.fill", title: L("popover.tile.pause"))
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(ActionTileStyle(prominent: false))
            }
            // Settings > Mes apps directly (device feedback 3, E9), on the app and device last
            // shown there (else the first device's first app): a tile beside the others, so the
            // device list starts at once and the footer keeps its buttons on one line.
            Button {
                model.settingsPane = .apps
                dismiss()
                NSApp.activate()
                openSettings()
            } label: {
                ActionTileLabel(symbol: "square.grid.2x2.fill", title: L("popover.myApps"))
            }
            .buttonStyle(ActionTileStyle(prominent: false))
            .hoverBubble(L("popover.myApps.help"), alignment: .trailing, below: true)
            .accessibilityLabel(L("popover.myApps.help"))
        }
    }

    private func setPause(_ date: Date?) {
        pausedUntil = date?.timeIntervalSince1970 ?? 0
        model.onNeedsEvaluation?()
    }

    @ViewBuilder private func devices(_ groups: [DeviceGroup]) -> some View {
        if groups.isEmpty {
            if model.unpairedDevices.isEmpty {
                Placeholder(symbol: "iphone.slash", text: L("popover.noDevice"))
            }
        } else {
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: 2) {
                    DeviceCard(group: group,
                               onWifiRefresh: { model.setWifiRefresh($0, for: group.id) },
                               onNotifies: { model.setNotifies($0, for: group.id) },
                               onRemove: {
                                   afterClosing {
                                       guard AppRowAlerts.confirmRemoveDevice() else { return }
                                       Task { await model.removeDevice(group.id) }
                                   }
                               })
                    if group.apps.isEmpty {
                        Text(L("popover.empty"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(group.apps) { entry in
                            AppRow(entry: entry, step: model.jobs[entry.id], canRefresh: model.canRefresh(entry),
                                   canManage: model.canManage(entry),
                                   canActOnDevice: model.canActOnDevice(entry),
                                   isUninstalling: model.uninstalling.contains(entry.id),
                                   isDataBusy: model.dataBusy.contains(entry.id),
                                   isRestoring: model.restoringApps.contains(entry.id),
                                   needsUSB: group.needsUSB, deviceName: group.name,
                                   percent: model.stepPercent[entry.id],
                                   isHighlighted: model.highlightedRow == entry.id,
                                   icon: model.icons.image(for: entry.record),
                                   onRefresh: { model.refreshNow(entry.job) },
                                   onUninstall: { uninstall(entry, deviceName: group.name) },
                                   onStopRefreshing: { stopRefreshing(entry, deviceName: group.name) },
                                   onPause: { until in AppActions.pause(entry, until: until, model: model) },
                                   onResume: { resume(entry) },
                                   onRemoveFromList: { removeFromList(entry, deviceName: group.name) },
                                   onBackUpNow: { AppDataActions.startBackUp(entry, model: model) },
                                   backupFraction: model.isBackingUp(entry.id) ? (model.backupFraction[entry.id] ?? -1) : nil,
                                   onCancelBackup: { model.cancelBackup(entry) },
                                   onXSideSettings: {
                                       // Settings > Mes apps, on this app.
                                       model.settingsApp = entry.id
                                       model.settingsPane = .apps
                                       dismiss()
                                       NSApp.activate()
                                       openSettings()
                                   },
                                   onUpdateAction: {
                                       let showSection = {
                                           model.openUpdateSection(entry.job)
                                           dismiss()
                                           NSApp.activate()
                                           openSettings()
                                       }
                                       if entry.record.updateSource == nil { showSection(); return }
                                       Task { if await model.checkUpdatesFromMenu(entry) { showSection() } }
                                   },
                                   crash: model.crashFlag(for: entry.id),
                                   onWhyCrash: {
                                       dismiss()
                                       model.explainCrash(entry.id)
                                   },
                                   onDismissCrash: { model.dismissCrash(entry.id) },
                                   globallyPaused: RefreshPause.until(pausedUntil) != nil,
                                   onDropTweaks: { urls in
                                       dismiss()
                                       NSApp.activate()
                                       openSettings()
                                       model.openSettingsAddingTweaks(urls, entry: entry)
                                   },
                                   onDropIPA: { url in
                                       dismiss()
                                       openWindow.presentInstall(url, model: model)
                                   })
                        }
                    }
                }
            }
        }
    }

    /// Closes the popover, then runs `alert` once XSide is active, on a later runloop turn: the
    /// confirmation shows alone, not over the panel (nor under the row's menu, still closing). A
    /// transient popover can't stay open under a modal alert, so it opens again once the alert is
    /// answered: the person stays in the panel, on the row they acted on.
    private func afterClosing(_ alert: @escaping @MainActor () -> Void) {
        dismiss()
        DispatchQueue.main.async {
            NSApp.activate()
            DispatchQueue.main.async {
                alert()
                reopen()
            }
        }
    }

    /// The row's actions (`AppActions`), their alerts shown once the panel is closed.
    private func uninstall(_ entry: AppEntry, deviceName: String) {
        AppActions.uninstall(entry, deviceName: deviceName, model: model, present: afterClosing)
    }

    private func stopRefreshing(_ entry: AppEntry, deviceName: String) {
        AppActions.stopRefreshing(entry, deviceName: deviceName, model: model, present: afterClosing)
    }

    /// No confirmation (undoing it is just stopping again), so the panel stays open: the row
    /// shows the refresh resumed (device feedback 2026-11-08: closing it read as a bug).
    private func resume(_ entry: AppEntry) {
        AppActions.resume(entry, model: model)
    }

    private func removeFromList(_ entry: AppEntry, deviceName: String) {
        AppActions.removeFromList(entry, deviceName: deviceName, model: model, present: afterClosing)
    }
}

/// After setup, the signing environment broke (Xcode removed, signed out, certificate gone): no
/// refresh can run until it's fixed in Settings.
struct EnvironmentBanner: View {
    let error: XSideError
    /// Called after Settings opens (the popover closes itself).
    var onOpen: () -> Void = {}
    /// Checks the environment again (a failed check); nil shows "Fix in Settings" instead.
    var onRecheck: (() -> Void)?
    var isChecking = false
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.octagon.fill")
                .font(.system(size: 15))
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 6) {
                Text(error.setupTitle).font(.system(size: 12.5, weight: .semibold))
                Text(error.environmentReason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                // A failed check has nothing to fix: checking again is the action.
                if error.isSetupCheckFailure, let onRecheck {
                    Button(L("onboarding.recheck"), action: onRecheck)
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.violet)
                        .controlSize(.small)
                        .disabled(isChecking)
                } else {
                    Button(L("environment.banner.fix")) {
                        onOpen()
                        NSApp.activate()
                        openSettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.violet)
                    .controlSize(.small)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// A new XSide version is out (found in the background): install it from here.
struct UpdateBanner: View {
    let version: String
    let install: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(Theme.brand)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(L("update.banner.title", version)).font(.system(size: 12.5, weight: .semibold))
                Text(L("update.banner.text")).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button(L("notification.update.install"), action: install)
                .buttonStyle(.borderedProminent)
                .tint(Theme.violet)
                .controlSize(.small)
        }
        .padding(10)
        .background(Theme.violet.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// `state.json` couldn't be fully read at launch: say what was lost, once (dismissed until next launch).
struct LibraryIssueBanner: View {
    let issue: LibraryLoadIssue
    /// Nil in Settings, where the line stays.
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 15))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(issue.localizedMessage)
                    .font(.system(size: 11.5))
                    .fixedSize(horizontal: false, vertical: true)
                if let onDismiss {
                    Button(L("background.hint.ok"), action: onDismiss)
                        .controlSize(.small)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

extension LibraryLoadIssue {
    var localizedMessage: String {
        switch self {
        case .recordsSkipped(let count): L("library.issue.recordsSkipped", count)
        case .restoredFromBackup: L("library.issue.restoredFromBackup")
        case .unreadable: L("library.issue.unreadable")
        }
    }
}

/// macOS beta with a release Xcode: a warning, nothing is blocked.
struct MacBetaBanner: View {
    /// Called after the download page opens (the popover closes itself).
    var onOpen: () -> Void = {}

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 15))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text(L("macBeta.banner.title")).font(.system(size: 12.5, weight: .semibold))
                Text(L("macBeta.banner.text"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(L("journey.xcode.downloadBeta")) {
                    NSWorkspace.shared.open(XcodeLauncher.betaURL)
                    onOpen()
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.violet)
                .controlSize(.small)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// "Finish setting up": a welcoming card whose button reopens the journey where it left off.
struct SetupCard: View {
    let action: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(Theme.brand, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: Theme.violet.opacity(0.3), radius: 8, y: 3)
            Text(L("journey.popover.title")).font(.system(size: 14, weight: .semibold))
            Text(L("journey.popover.text"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button(L("journey.popover.button"), action: action)
                .buttonStyle(GradientButtonStyle())
                .padding(.top, 4)
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct Placeholder: View {
    let symbol: String
    let text: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .padding(.horizontal, 12)
        .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

private struct DropHighlight: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.regularMaterial)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.violet, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            VStack(spacing: 8) {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(Theme.brand)
                Text(L("popover.dropHint"))
                    .font(.system(size: 13, weight: .medium))
            }
        }
        .padding(4)
        .allowsHitTesting(false)
        .transition(.opacity)
    }
}

/// "~N/10 App IDs left…", then icon tiles: Settings, What's New, logs, the version, Quit.
private struct PopoverFooter: View {
    let model: AppModel
    let appIDsRemaining: Int?
    var appIDReleases: [Date] = []
    var showsSettings = true
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.closePopover) private var dismiss

    private var version: String { "\(Bundle.main.shortVersion ?? "") β" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let appIDsRemaining {
                AppIDStrip(remaining: appIDsRemaining, releases: appIDReleases)
            }
            PopoverDivider()
            HStack(spacing: 6) {
                if showsSettings {
                    IconTile(symbol: "gearshape.fill", help: L("popover.settings"), tipAlignment: .leading) {
                        // A signing problem opens on its fix.
                        model.settingsPane = model.environmentFailed ? .signing : .general
                        dismiss()
                        NSApp.activate()
                        openSettings()
                    }
                    IconTile(symbol: "sparkles", help: L("whatsNew.window")) {
                        dismiss()
                        openWindow.presentWhatsNew()
                    }
                    IconTile(image: .githubMark, help: L("settings.github")) {
                        dismiss()
                        NSWorkspace.shared.open(AppLinks.repository)
                    }
                    IconTile(symbol: "ladybug.fill", help: L("popover.reportBug")) {
                        dismiss()
                        Diagnostics.reportIssue(model: model) // a filled-in issue and the logs archive
                    }
                    // Last of the row (device round 2, item 15; « Exporter les journaux » went:
                    // « Signaler un bug » brings the logs).
                    IconTile(symbol: "info.circle.fill", help: L("popover.about")) {
                        model.settingsPane = .about
                        dismiss()
                        NSApp.activate()
                        openSettings()
                    }
                }
                Spacer()
                Text(version)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                // Confirmed by `AppDelegate.applicationShouldTerminate` while it would stop a refresh:
                // the popover closes first, so a cancelled quit doesn't leave it open behind.
                IconTile(symbol: "power", help: L("popover.quit"), tipAlignment: .trailing) {
                    dismiss()
                    DispatchQueue.main.async { NSApp.terminate(nil) }
                }
                .keyboardShortcut("q")
            }
        }
    }
}

/// The week's 10 App IDs as segments (used ones in the brand gradient, each with the day it frees
/// up), the count, and when the next one frees up.
private struct AppIDStrip: View {
    let remaining: Int
    let releases: [Date]
    static let limit = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 3) {
                ForEach(0..<Self.limit, id: \.self) { index in
                    let release = index < releases.count ? releases[index] : nil
                    Capsule()
                        .fill(release == nil ? AnyShapeStyle(Color.primary.opacity(0.1)) : AnyShapeStyle(Theme.brand))
                        .frame(height: 5)
                }
            }
            HStack(spacing: 4) {
                Text(L("popover.appIDsRemaining", remaining))
                if let next = releases.first {
                    Text("·")
                    Text(L("popover.appIDs.next", next.formatted(.relative(presentation: .named).locale(appLocale))))
                }
            }
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
    }
}

/// A thin separator, lighter than `Divider` on the glass.
private struct PopoverDivider: View {
    var body: some View {
        Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
    }
}

/// A faint brand wash behind the popover's material.
private struct PopoverTint: View {
    var body: some View {
        Theme.brandWash
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

/// Big square-ish tile: an icon over its title. Four share the row (with "Mes apps"), so a title
/// wraps to two lines rather than being cut ("Installer / une app"); its box is always two lines
/// tall, so the icons line up.
private struct ActionTileLabel: View {
    let symbol: String
    let title: String

    var body: some View {
        // Icon and title as one block, centered both ways in the tile: a one-line title no longer sits
        // high above an empty second line (Anthony: « centrer tout le bloc dans la case »).
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 20, weight: .semibold))
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .frame(height: 64)
    }
}

/// `prominent`: the brand gradient with white content; else a glass tile with brand content.
private struct ActionTileStyle: ButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        ActionTileBody(configuration: configuration, prominent: prominent)
    }
}

private struct ActionTileBody: View {
    let configuration: ButtonStyleConfiguration
    let prominent: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }

    var body: some View {
        configuration.label
            .foregroundStyle(prominent ? AnyShapeStyle(.white) : AnyShapeStyle(Theme.brand))
            .background {
                if prominent {
                    shape.fill(Theme.brand)
                        .shadow(color: Theme.violet.opacity(isHovering ? 0.5 : 0.35), radius: isHovering ? 8 : 5, y: 2)
                } else {
                    // An opaque card under the tint: the popover is translucent, and a bare 9 % tint
                    // vanished over a busy or dark app behind it (Anthony: « presque illisible »).
                    ZStack {
                        shape.fill(Color(nsColor: .windowBackgroundColor).opacity(0.92))
                        shape.fill(Theme.violet.opacity(isHovering ? 0.22 : 0.13))
                    }
                    .shadow(color: .black.opacity(0.14), radius: 3, y: 1)
                }
            }
            .overlay(shape.strokeBorder(prominent ? Color.white.opacity(0.25) : Theme.violet.opacity(0.4), lineWidth: 1))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(shape)
            .onHover { isHovering = $0 && isEnabled }
            .animation(.easeOut(duration: 0.15), value: isHovering)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// Automatic refreshes are paused: until when, and "Resume".
private struct PausedBanner: View {
    let until: Date
    let resume: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(Color(nsColor: .systemOrange))
            Text(RefreshPause.label(until))
                .font(.system(size: 12, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(L("settings.pause.resume"), action: resume)
                .controlSize(.small)
        }
        .padding(10)
        .background(Color(nsColor: .systemOrange).opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Small icon-only footer tile, with its name as tooltip.
private struct IconTile: View {
    let icon: Image
    let help: String
    /// Where the hover bubble lines up: the edge tiles keep it inside the popover.
    var tipAlignment: HorizontalAlignment = .center
    let action: () -> Void
    @State private var isHovering = false
    @State private var showsTip = false
    @State private var frame: CGRect = .zero

    init(symbol: String, help: String, tipAlignment: HorizontalAlignment = .center, action: @escaping () -> Void) {
        self.init(image: Image(systemName: symbol), help: help, tipAlignment: tipAlignment, action: action)
    }

    init(image: Image, help: String, tipAlignment: HorizontalAlignment = .center, action: @escaping () -> Void) {
        icon = image
        self.help = help
        self.tipAlignment = tipAlignment
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            icon
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isHovering ? AnyShapeStyle(Theme.brand) : AnyShapeStyle(.secondary))
                .frame(width: 32, height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isHovering ? AnyShapeStyle(Theme.violet.opacity(0.14)) : AnyShapeStyle(Theme.cardFill)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // System tooltips don't show in a popover: a bubble above the tile after a short pause.
        // Its own (one hover tracking per tile: the hoverBubble modifier would add a second).
        // Kept inside the panel (device round 2, item 14: « Exporter les journaux » spilled out).
        .overlay(alignment: Alignment(horizontal: tipAlignment, vertical: .top)) {
            if showsTip {
                PanelBubble.label(help)
                    .offset(x: PanelBubble.shift(help, anchor: frame, alignment: tipAlignment), y: -30)
                    .transition(.opacity.combined(with: .offset(y: 4)))
                    .allowsHitTesting(false)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PanelBubble.space)) } action: { frame = $0 }
        .onHover { isHovering = $0 }
        .zIndex(showsTip ? 1 : 0)
        .task(id: isHovering) {
            guard isHovering else { showsTip = false; return }
            try? await Task.sleep(for: .milliseconds(450))
            if !Task.isCancelled { showsTip = true }
        }
        .accessibilityLabel(help)
        .animation(.easeOut(duration: 0.12), value: isHovering)
        .animation(.easeOut(duration: 0.15), value: showsTip)
    }
}

extension View {
    /// A label bubble shown after a short pause on hover, above the view (or below it). System
    /// tooltips don't show in a popover. Works on disabled controls too.
    func hoverBubble(_ text: String, alignment: HorizontalAlignment = .center, below: Bool = false) -> some View {
        modifier(HoverBubble(text: text, alignment: alignment, below: below))
    }
}

private struct HoverBubble: ViewModifier {
    let text: String
    let alignment: HorizontalAlignment
    let below: Bool
    @State private var isHovering = false
    @State private var shows = false
    @State private var frame: CGRect = .zero

    func body(content: Content) -> some View {
        content
            .overlay(alignment: Alignment(horizontal: alignment, vertical: below ? .bottom : .top)) {
                if shows {
                    // Its own width (it wrapped word by word in the tile's width: « Tout rafraîchir »,
                    // device round 2, item 11), inside the panel.
                    PanelBubble.label(text)
                        .alignmentGuide(below ? .bottom : .top) { d in below ? d[.top] - 6 : d[.bottom] + 6 }
                        .offset(x: PanelBubble.shift(text, anchor: frame, alignment: alignment))
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PanelBubble.space)) } action: { frame = $0 }
            .zIndex(shows ? 1 : 0)
            .onHover { isHovering = $0 }
            .task(id: isHovering) {
                guard isHovering else { shows = false; return }
                try? await Task.sleep(for: .milliseconds(450))
                if !Task.isCancelled { shows = true }
            }
            .animation(.easeOut(duration: 0.15), value: shows)
    }
}

/// The panel's hover bubbles: their text at its own width (up to 240 pt, wrapping beyond) and
/// moved back inside the panel when lined up with their control would cross its edge
/// (`BubblePlacement`). Panel coordinates: the panel's root names its space `space`.
@MainActor enum PanelBubble {
    static let space = "xside.panel"
    static let panelWidth: CGFloat = 340
    private static let padding: CGFloat = 8

    static func textWidth(_ text: String) -> CGFloat {
        let natural = text.split(separator: "\n").map { (String($0) as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium)]).width }.max() ?? 0
        return BubblePlacement.textWidth(natural: natural)
    }

    static func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .multilineTextAlignment(.leading)
            .frame(width: textWidth(text), alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, padding)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
    }

    /// The shift that keeps `text`'s bubble inside the panel, against a control at `anchor`.
    static func shift(_ text: String, anchor: CGRect, alignment: HorizontalAlignment) -> CGFloat {
        guard anchor.width > 0 else { return 0 }
        let a: BubblePlacement.Alignment = alignment == .leading ? .leading : alignment == .trailing ? .trailing : .center
        return BubblePlacement.shift(anchorMinX: anchor.minX, anchorWidth: anchor.width,
                                     bubbleWidth: textWidth(text) + 2 * padding, alignment: a, panelWidth: panelWidth)
    }
}

extension Image {
    /// GitHub's mark (App/Resources/GitHubMark.svg), tinted like an SF Symbol; a code symbol when
    /// it isn't bundled (`swift run`).
    static var githubMark: Image {
        guard let url = Bundle.main.url(forResource: "GitHubMark", withExtension: "svg"),
              let image = NSImage(contentsOf: url) else {
            return Image(systemName: "chevron.left.forwardslash.chevron.right")
        }
        image.isTemplate = true
        image.size = NSSize(width: 13, height: 13)
        return Image(nsImage: image)
    }
}
