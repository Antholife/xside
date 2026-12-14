import AppKit
import SwiftUI
import XSideCore

// The preference steps of the journey: each shows the current defaults (« Continuer » keeps them) and
// writes the very settings Settings shows, through the same keys and controls.

/// When XSide refreshes: how long before expiry, only on mains power, at which hours.
struct RefreshStepView: View {
    let model: AppModel
    @AppStorage(BackgroundEngine.refreshDaysBeforeKey) private var refreshDaysBefore = 2
    @AppStorage(BackgroundEngine.acOnlyKey) private var acOnly = false
    @AppStorage(BackgroundEngine.preferredHoursKey) private var preferredHours = ""
    @AppStorage(BackgroundEngine.pausedUntilKey) private var pausedUntil = 0.0
    @AppStorage(AppModel.forgetDeletedAppsKey) private var forgetDeletedApps = true

    var body: some View {
        JourneyPage(symbol: "arrow.triangle.2.circlepath", title: L("journey.refresh.title"),
                    subtitle: L("journey.refresh.subtitle")) {
            VStack(spacing: 10) {
                JourneyOptionRow(symbol: "calendar.badge.clock", title: L("settings.refreshDaysBefore"),
                                 note: L("settings.refreshDaysBefore.note")) {
                    Picker(L("settings.refreshDaysBefore"), selection: $refreshDaysBefore) {
                        ForEach(RefreshPlanner.daysBeforeChoices, id: \.self) { days in
                            Text(L(days == 1 ? "settings.refreshDaysBefore.one" : "settings.refreshDaysBefore.many", days)).tag(days)
                        }
                    }
                    .journeyMenu()
                }
                JourneyOptionRow(symbol: "powerplug", title: L("settings.acOnly"), note: L("settings.acOnly.note")) {
                    Toggle(L("settings.acOnly"), isOn: $acOnly).journeySwitch()
                }
                JourneyOptionRow(symbol: "moon.stars.fill", title: L("settings.hours"), note: L("settings.hours.note")) {
                    Picker(L("settings.hours"), selection: $preferredHours) {
                        Text(L("settings.hours.any")).tag("")
                        Text(L("settings.hours.night")).tag(RefreshPolicy.Hours.night.rawValue)
                        Text(L("settings.hours.evening")).tag(RefreshPolicy.Hours.evening.rawValue)
                    }
                    .journeyMenu()
                }
                JourneyOptionRow(symbol: "trash.slash.fill", title: L("settings.forgetDeletedApps"),
                                 note: L("settings.forgetDeletedApps.note")) {
                    Toggle(L("settings.forgetDeletedApps"), isOn: $forgetDeletedApps).journeySwitch()
                }
                pauseRow
            }
        }
        // As in Settings: a new rule may make a refresh due now.
        .onChange(of: refreshDaysBefore) { model.onNeedsEvaluation?() }
        .onChange(of: preferredHours) { model.onNeedsEvaluation?() }
    }

    /// The pause of automatic refreshes, as in Settings.
    private var pauseRow: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let until = RefreshPause.until(pausedUntil, now: context.date)
            JourneyOptionRow(symbol: until == nil ? "pause.circle" : "pause.circle.fill",
                             title: until.map(RefreshPause.label) ?? L("settings.pause"),
                             note: L("journey.refresh.pause.note")) {
                if until != nil {
                    Button(L("settings.pause.resume")) { setPause(nil) }
                } else {
                    Menu(L("settings.pause.menu")) { RefreshPause.choices { setPause($0) } }
                        .fixedSize()
                }
            }
        }
    }

    private func setPause(_ date: Date?) {
        pausedUntil = date?.timeIntervalSince1970 ?? 0
        model.onNeedsEvaluation?()
    }
}

/// What the install window does by default.
struct InstallStepView: View {
    @AppStorage(AppModel.reviewInstallOptionsKey) private var reviewInstallOptions = true
    @AppStorage(AppModel.openAppAfterInstallKey) private var openAppAfterInstall = true
    @AppStorage(AppModel.openTrustSettingsKey) private var openTrustSettings = true

    var body: some View {
        JourneyPage(symbol: "square.and.arrow.down.on.square.fill", title: L("journey.install.title"),
                    subtitle: L("journey.install.subtitle")) {
            VStack(spacing: 10) {
                JourneyOptionRow(symbol: "slider.horizontal.3", title: L("settings.reviewOptions"),
                                 note: L("settings.reviewOptions.note")) {
                    Toggle(L("settings.reviewOptions"), isOn: $reviewInstallOptions).journeySwitch()
                }
                JourneyOptionRow(symbol: "arrow.up.forward.app.fill", title: L("settings.openAppAfterInstall"),
                                 note: L("settings.openAppAfterInstall.note")) {
                    Toggle(L("settings.openAppAfterInstall"), isOn: $openAppAfterInstall).journeySwitch()
                }
                JourneyOptionRow(symbol: "checkmark.shield.fill", title: L("settings.openTrustSettings"),
                                 note: L("settings.openTrustSettings.note")) {
                    Toggle(L("settings.openTrustSettings"), isOn: $openTrustSettings).journeySwitch()
                        .disabled(!openAppAfterInstall)
                }
            }
        }
    }
}

/// The XSide module in the apps: what it brings, and what new installs start with (each app then
/// keeps its own settings, on the Mac and on the iPhone).
struct InAppsStepView: View {
    @AppStorage(AppModel.inAppShowValidityKey) private var showValidity = true
    @AppStorage(AppModel.inAppAlertLateKey) private var alertLate = true
    @AppStorage(AppModel.inAppRefreshCardKey) private var refreshCard = true
    @AppStorage(AppModel.deviceReminderKey) private var reminder = true
    @AppStorage(AppModel.inAppLanguageKey) private var language = MessageLanguage.automatic.rawValue
    @AppStorage(AppModel.installWithoutFeaturesKey) private var withoutFeatures = false
    @State private var confirmingNoFeatures = false

    /// The stored defaults (the `@AppStorage` values above keep the step current).
    private var defaults: InAppSettings {
        _ = (showValidity, alertLate, refreshCard, reminder, language)
        return AppModel.inAppDefaults(at: Date())
    }

    var body: some View {
        JourneyPage(symbol: "app.badge.checkmark.fill", title: L("journey.inApps.title"),
                    subtitle: L("journey.inApps.subtitle")) {
            VStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 10) {
                    FeatureRow(symbol: "text.bubble.fill", text: L("journey.inApps.messages"))
                    FeatureRow(symbol: "gearshape.fill", text: L("journey.inApps.settings"))
                    FeatureRow(symbol: "iphone.radiowaves.left.and.right", text: L("journey.inApps.live"))
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
                JourneyOptionRow(symbol: "text.bubble", title: L("inApp.messages"), note: defaults.derivedLevel.note) {
                    MessagesMenu(level: defaults.derivedLevel) { level in
                        AppModel.setInAppDefaults(defaults.applying(level: level, at: Date(), by: .mac))
                    }
                    .fixedSize()
                }
                option(.showValidity, $showValidity)
                option(.alertLate, $alertLate)
                option(.refreshCard, $refreshCard)
                option(.reminder, $reminder)
                JourneyOptionRow(symbol: "globe", title: L("inApp.language"), note: L("inApp.language.note")) {
                    LanguagePicker(language: defaults.language.value) { language = $0.rawValue }
                        .fixedSize()
                }
                // Apart, and confirmed as in Settings: no module at all in the apps.
                JourneyOptionRow(symbol: "app.dashed", title: L("settings.withoutFeatures"),
                                 note: L("settings.withoutFeatures.note")) {
                    Toggle(L("settings.withoutFeatures"), isOn: Binding(get: { withoutFeatures }, set: { on in
                        if on { confirmingNoFeatures = true } else { withoutFeatures = false }
                    }))
                    .journeySwitch()
                }
                JourneyFootnote(text: L("journey.inApps.footer"))
            }
        }
        .sheet(isPresented: $confirmingNoFeatures) {
            NoFeaturesConfirmation(appName: nil) { withoutFeatures = true }
        }
    }

    private func option(_ option: InAppOption, _ value: Binding<Bool>) -> some View {
        JourneyOptionRow(symbol: option.symbol, title: option.title, note: option.note) {
            Toggle(option.title, isOn: value).journeySwitch()
        }
    }
}

/// The app data XSide backs up by default for new installs.
struct DataStepView: View {
    @AppStorage(AppModel.backupDefaultKey) private var backupNew = true
    @AppStorage(AppModel.backupBeforeUpdateDefaultKey) private var backupBeforeUpdate = true
    @AppStorage(AppModel.backupCachesDefaultKey) private var backupCaches = true
    @AppStorage(AppModel.backupRetentionKey) private var retention = 3

    var body: some View {
        JourneyPage(symbol: "externaldrive.fill.badge.timemachine", title: L("journey.data.title"),
                    subtitle: L("journey.data.subtitle")) {
            VStack(spacing: 10) {
                JourneyOptionRow(symbol: "tray.and.arrow.down.fill", title: L("settings.appData.backupNew"),
                                 note: L("settings.appData.backupNew.note")) {
                    Toggle(L("settings.appData.backupNew"), isOn: $backupNew).journeySwitch()
                }
                JourneyOptionRow(symbol: "arrow.uturn.backward.circle.fill", title: L("settings.appData.beforeUpdate"),
                                 note: L("settings.appData.beforeUpdate.note")) {
                    Toggle(L("settings.appData.beforeUpdate"), isOn: $backupBeforeUpdate).journeySwitch()
                }
                JourneyOptionRow(symbol: "archivebox.fill", title: L("settings.appData.caches"),
                                 note: L("settings.appData.caches.note")) {
                    Toggle(L("settings.appData.caches"), isOn: $backupCaches).journeySwitch()
                }
                JourneyOptionRow(symbol: "clock.arrow.circlepath", title: L("settings.appData.retention"),
                                 note: L("settings.appData.retention.note")) {
                    Picker(L("settings.appData.retention"), selection: $retention) {
                        ForEach([1, 2, 3, 5, 10, 20], id: \.self) { n in
                            Text(L(n == 1 ? "settings.appData.retention.one" : "settings.appData.retention.many", n)).tag(n)
                        }
                    }
                    .journeyMenu()
                }
                JourneyFootnote(text: L("journey.data.footer"))
            }
        }
    }
}

/// App updates from a GitHub repo: how often XSide looks, and what it keeps of the downloads.
struct UpdatesStepView: View {
    @AppStorage(AppModel.updateCheckIntervalKey) private var updateCheckSeconds = UpdateSchedule.interval
    @AppStorage(AppModel.keepDownloadsKey) private var keepDownloads = false
    @AppStorage(AppModel.downloadsFolderKey) private var downloadsFolder = ""
    @AppStorage(AppModel.keptIPAReplacesPreviousKey) private var replacePreviousIPA = false

    var body: some View {
        JourneyPage(symbol: "arrow.up.circle.fill", title: L("journey.updates.title"),
                    subtitle: L("journey.updates.subtitle")) {
            VStack(spacing: 10) {
                JourneyOptionRow(symbol: "clock.arrow.circlepath", title: L("settings.updateFrequency"),
                                 note: L("settings.updateFrequency.note")) {
                    UpdateIntervalControl(
                        seconds: Binding(get: { updateCheckSeconds <= 0 ? 0 : max(updateCheckSeconds, UpdateSchedule.minimumInterval) },
                                         set: { updateCheckSeconds = $0 ?? UpdateSchedule.interval }),
                        allowsNever: true)
                        .fixedSize()
                }
                JourneyOptionRow(symbol: "square.and.arrow.down.fill", title: L("settings.downloads.keep"),
                                 note: L("settings.downloads.keep.note")) {
                    Toggle(L("settings.downloads.keep"), isOn: $keepDownloads).journeySwitch()
                }
                if keepDownloads {
                    JourneyOptionRow(symbol: "folder.fill", title: L("settings.downloads.folder"),
                                     note: downloadsFolder.isEmpty ? L("settings.downloads.none")
                                         : (downloadsFolder as NSString).abbreviatingWithTildeInPath) {
                        Button(L("settings.downloads.choose"), action: chooseFolder)
                    }
                    JourneyOptionRow(symbol: "arrow.triangle.swap", title: L("settings.downloads.onUpdate"),
                                     note: L("settings.downloads.onUpdate.note")) {
                        Picker(L("settings.downloads.onUpdate"), selection: $replacePreviousIPA) {
                            Text(L("settings.downloads.onUpdate.keep")).tag(false)
                            Text(L("settings.downloads.onUpdate.replace")).tag(true)
                        }
                        .journeyMenu()
                    }
                }
            }
            .animation(.smooth, value: keepDownloads)
        }
    }

    /// The folder kept IPAs are copied into, as in Settings.
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L("settings.downloads.choose")
        if !downloadsFolder.isEmpty { panel.directoryURL = URL(fileURLWithPath: downloadsFolder) }
        if panel.runModal() == .OK, let url = panel.url { downloadsFolder = url.path }
    }
}

/// XSide's own updates (Sparkle), as in Settings > Général > Mises à jour.
struct XSideUpdatesStepView: View {
    let updater: Updater
    @State private var automatic = false
    @State private var installsAutomatically = false
    @State private var frequency = Updater.Frequency.daily
    @State private var channel = Updater.Channel.beta

    var body: some View {
        JourneyPage(symbol: "sparkles", title: L("journey.xsideUpdates.title"),
                    subtitle: L("journey.xsideUpdates.subtitle")) {
            VStack(spacing: 10) {
                JourneyOptionRow(symbol: "arrow.clockwise.circle.fill", title: L("updates.automatic"),
                                 note: L("updates.frequency.note")) {
                    Toggle(L("updates.automatic"), isOn: $automatic).journeySwitch()
                }
                JourneyOptionRow(symbol: "calendar", title: L("updates.frequency")) {
                    Picker(L("updates.frequency"), selection: $frequency) {
                        Text(L("updates.frequency.hourly")).tag(Updater.Frequency.hourly)
                        Text(L("updates.frequency.daily")).tag(Updater.Frequency.daily)
                        Text(L("updates.frequency.weekly")).tag(Updater.Frequency.weekly)
                        Text(L("updates.frequency.monthly")).tag(Updater.Frequency.monthly)
                    }
                    .journeyMenu()
                    .disabled(!automatic)
                }
                JourneyOptionRow(symbol: "square.and.arrow.down.badge.checkmark", title: L("updates.autoInstall"),
                                 note: L("updates.autoInstall.detail")) {
                    Toggle(L("updates.autoInstall"), isOn: $installsAutomatically).journeySwitch()
                        .disabled(!automatic)
                }
                JourneyOptionRow(symbol: "flask.fill", title: L("updates.channel"),
                                 note: Updater.Channel.stableAvailable ? nil : L("updates.channel.noStable")) {
                    Picker(L("updates.channel"), selection: $channel) {
                        Text(L("updates.channel.beta")).tag(Updater.Channel.beta)
                        Text(L("updates.channel.stable")).tag(Updater.Channel.stable)
                            .selectionDisabled(!Updater.Channel.stableAvailable)
                    }
                    .journeyMenu()
                }
            }
        }
        .onAppear {
            automatic = updater.automaticallyChecks
            installsAutomatically = updater.automaticallyInstalls
            frequency = updater.frequency
            channel = Updater.channel
        }
        .onChange(of: automatic) { _, on in updater.automaticallyChecks = on }
        .onChange(of: installsAutomatically) { _, on in updater.automaticallyInstalls = on }
        .onChange(of: frequency) { _, value in updater.frequency = value }
        .onChange(of: channel) { _, value in Updater.channel = value }
    }
}

/// A short line under a step's options.
struct JourneyFootnote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
    }
}
