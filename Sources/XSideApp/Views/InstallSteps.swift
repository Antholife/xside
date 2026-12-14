import SwiftUI
import XSideCore

/// ① Appareils · ② Installation · ③ Compatibilité · ④ Tweaks · ⑤ Module XSide dans l'app: where the install
/// window is; each step can be clicked.
struct StepBar: View {
    let flow: InstallFlow

    /// The five fixed steps, plus "Données" last when the app has a backup to restore. The module
    /// step uses its short label here so six steps fit the window; its full name is the step's own title.
    private var titles: [String] {
        var all = [L("install.steps.devices"), L("install.steps.options"), L("install.steps.compatibility"),
                   L("install.steps.tweaks"), L("install.steps.inApp.short")]
        if flow.hasRestorableBackup { all.append(L("install.steps.data")) }
        return all
    }

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                if index > 0 {
                    Capsule()
                        .fill(index <= flow.step ? AnyShapeStyle(Theme.brand) : AnyShapeStyle(Color.primary.opacity(0.12)))
                        .frame(height: 2)
                        .frame(minWidth: 6, maxWidth: 16)
                }
                Button {
                    withAnimation(.smooth(duration: 0.2)) { flow.go(to: index) }
                } label: {
                    HStack(spacing: 6) {
                        ZStack {
                            Circle().fill(index <= flow.step ? AnyShapeStyle(Theme.brand) : AnyShapeStyle(Theme.cardFill))
                            if index < flow.step {
                                Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy))
                            } else {
                                Text("\(index + 1)").font(.system(size: 11, weight: .bold, design: .rounded))
                            }
                        }
                        .foregroundStyle(index <= flow.step ? .white : .secondary)
                        .frame(width: 20, height: 20)
                        Text(title)
                            .font(.system(size: 12, weight: index == flow.step ? .semibold : .regular))
                            .foregroundStyle(index == flow.step ? .primary : .secondary)
                            .lineLimit(1)
                            // No .fixedSize(): if six steps plus a long locale would overflow 720 pt,
                            // the titles shrink a hair instead of pushing the whole window off-screen.
                            .minimumScaleFactor(0.8)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(index == flow.step ? Theme.violet.opacity(0.12) : .clear, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("install.steps.a11y", index + 1, titles.count, title))
                .accessibilityAddTraits(index == flow.step ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// Step ⑤: the XSide module in the app for every checked device, with where each device stands.
struct InAppStep: View {
    let model: AppModel
    @Bindable var flow: InstallFlow

    private var appName: String {
        flow.draft.name.isEmpty ? flow.info?.name ?? flow.ipa.deletingPathExtension().lastPathComponent : flow.draft.name
    }

    /// The checked devices; those where the app already is show their status.
    private var lines: [DeviceSyncLine] {
        let record = model.records.first { $0.id == flow.existing?.id }
        return flow.deviceIDs.map { id in
            DeviceSyncLine(deviceID: id, deviceName: model.deviceName(id),
                           installation: record?.installations.first { $0.deviceID == id },
                           lastSeen: record.flatMap { model.channelSeen[JobKey(recordID: $0.id, deviceID: id)] },
                           live: record.map { model.isLive(JobKey(recordID: $0.id, deviceID: id)) } ?? false,
                           connectedBefore: record.flatMap { model.connectedBefore($0, deviceID: id) })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(L("install.steps.inApp"))
            InAppSettingsSection(
                settings: flow.inApp, appName: appName,
                hasFeatures: Binding(get: { !flow.withoutXSideFeatures }, set: { on in
                    flow.draft.withoutXSideFeatures = !on
                }),
                edit: { change in flow.editInApp(change) },
                statuses: flow.existing == nil ? [] : lines,
                columns: true)
        }
    }
}

/// Without the steps (an app already installed, "Revoir les options" off): every option the
/// install will apply, each group with "Modifier".
struct InstallSummaryView: View {
    let model: AppModel
    let flow: InstallFlow

    var body: some View {
        let info = flow.info
        let duoOn = flow.deviceIDs.filter { flow.duoDevices.contains($0) && model.duoState(for: $0, app: info?.duo).canTurnOn }
        let iCloudOn = flow.deviceIDs.filter(flow.iCloudDevices.contains)
        let lines = InstallSummary.lines(options: flow.draft.options, inApp: flow.inApp,
                                         withoutXSideFeatures: flow.withoutXSideFeatures,
                                         openAppAfter: flow.openAppAfter, openTrustPage: flow.openTrustPage,
                                         offersKeychain: info?.sharedKeychainGroups.isEmpty == false,
                                         duoDevices: duoOn.map(deviceName),
                                         offersDuo: flow.deviceIDs.contains { model.isDuo($0) },
                                         iCloudDevices: iCloudOn.map(deviceName),
                                         // Step ② shows the iCloud card for every target (morning review M5).
                                         offersICloud: !flow.deviceIDs.isEmpty,
                                         legacy32: info?.hasLegacy32,
                                         tweaks: flow.deviceIDs.map { id in
                                             let on = flow.tweaks.filter { $0.isEnabled(on: id) }
                                             let converted = on.filter { if case .converted? = $0.verdict(on: id) { true } else { false } }
                                             return InstallSummary.DeviceTweaks(device: deviceName(id), count: on.count,
                                                                                converted: converted.count)
                                         },
                                         // Only what will be saved: a valid link and a chosen variant
                                         // (`persistUpdateSource` keeps nothing otherwise).
                                         updateSource: flow.draft.updateVariant == nil ? nil
                                             : GitHubSource.parse(flow.draft.updateSourceURL).map {
                                                 (repo: "\($0.owner)/\($0.repo)", mode: flow.draft.updateMode)
                                             })
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle(L("install.summary.title"))
            group(L("install.optionsTitle"), lines.install, step: InstallFlow.optionsStep)
            // The compatibility fixes have their own step now.
            if !lines.fixes.isEmpty { group(L("fixes.section"), lines.fixes, step: InstallFlow.compatibilityStep) }
            if !lines.tweaks.isEmpty { group(L("tweaks.section"), lines.tweaks, step: InstallFlow.tweaksStep) }
            group(L("install.steps.inApp"), lines.inApp, step: InstallFlow.inAppStep)
            if flow.hasRestorableBackup { dataGroup }
            Text(L("install.summary.note", info?.name ?? ""))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func group(_ title: String, _ lines: [InstallSummary.Line], step: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title).font(.system(size: 12, weight: .semibold))
                Spacer()
                Button(L("install.summary.edit")) {
                    withAnimation(.smooth(duration: 0.2)) { flow.go(to: step) }
                }
                .buttonStyle(.link)
                .font(.system(size: 12))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                let (name, value) = text(line)
                HStack(alignment: .firstTextBaseline) {
                    Text(name).font(.system(size: 12))
                    Spacer(minLength: 12)
                    Text(value)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
            }
            .padding(.vertical, 2)
        }
        .padding(.bottom, 4)
        .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// The "Données" choice, with "Modifier" to its step.
    private var dataGroup: some View {
        let value: String = switch flow.dataChoice {
        case .restore(let id):
            flow.dataSnapshots.first { $0.id == id }
                .map { "\($0.deviceName) · " + $0.createdAt.formatted(date: .abbreviated, time: .shortened) }
                ?? L("install.data.restore")
        case .none: L("install.data.none")
        case .delete: L("install.data.delete")
        }
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("install.steps.data")).font(.system(size: 12, weight: .semibold))
                Spacer()
                Button(L("install.summary.edit")) {
                    withAnimation(.smooth(duration: 0.2)) { flow.go(to: InstallFlow.dataStep) }
                }
                .buttonStyle(.link)
                .font(.system(size: 12))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            HStack(alignment: .firstTextBaseline) {
                Text(L("install.data.summary")).font(.system(size: 12))
                Spacer(minLength: 12)
                Text(value).font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .accessibilityElement(children: .combine)
        }
        .padding(.bottom, 4)
        .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func yesNo(_ on: Bool) -> String { L(on ? "install.summary.yes" : "install.summary.no") }

    private func deviceName(_ id: String) -> String {
        model.deviceName(id)
    }

    private func text(_ line: InstallSummary.Line) -> (String, String) {
        switch line {
        case .appUnchanged: (L("install.summary.app"), L("install.summary.asInIPA"))
        case .displayName(let v): (L("install.field.name"), v)
        case .bundleID(let v): (L("install.field.bundleID"), v)
        case .version(let v): (L("install.field.version"), v)
        case .customIcon: (L("install.field.icon"), L("install.summary.custom"))
        case .fileSharing: (L("install.field.fileSharing"), yesNo(true))
        case .iPadFullScreen: (L("install.field.iPadFullScreen"), yesNo(true))
        case .proMotion: (L("install.field.proMotion"), yesNo(true))
        case .minimumOS(let v): (L("install.field.minOS"), v)
        case .shareKeychain(let on):
            (L("install.field.shareKeychain", flow.info.map(InstallOptionsSection.vendor(of:)) ?? ""), yesNo(on))
        case .backupData(let on): (L("install.backupData"), yesNo(on))
        case .updateSource(let repo, let mode):
            (L("update.source.title"), repo + " · " + L(mode == .auto ? "update.mode.auto" : "update.mode.notify"))
        case .duoCompatibility(let devices):
            (L("duo.option"), devices.isEmpty ? yesNo(false) : devices.joined(separator: ", "))
        case .iCloudSignedOut(let devices):
            (L("icloud.option"), devices.isEmpty ? yesNo(false) : devices.joined(separator: ", "))
        case .legacy32(let applied):
            (L("fixes.legacy32.title"), L(applied == true ? "fixes.legacy32.short.applied"
                                          : applied == false ? "fixes.legacy32.short.notApplied" : "fixes.legacy32.badge"))
        case .openAppAfter(let on): (L("settings.openAppAfterInstall"), yesNo(on))
        case .openTrustPage(let on): (L("settings.openTrustSettings"), yesNo(on))
        case .xsideFeatures(let on): (L("inApp.features"), yesNo(on))
        case .messages(let level): (L("inApp.messages"), level.label)
        case .showValidity(let on): (InAppOption.showValidity.title, yesNo(on))
        case .alertLate(let on): (InAppOption.alertLate.title, yesNo(on))
        case .refreshCard(let on): (InAppOption.refreshCard.title, yesNo(on))
        case .reminder(let on): (InAppOption.reminder.title, yesNo(on))
        case .language(let language): (L("inApp.language"), language.label)
        case .autoRefresh(let on): (L("inApp.autoRefresh"), yesNo(on))
        case .tweaks(let device, let count, let converted):
            (device ?? L("install.summary.tweaks"), L("install.summary.tweaks.count", count, converted))
        }
    }
}
