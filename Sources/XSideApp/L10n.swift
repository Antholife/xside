import Foundation
import SwiftUI
import XSideCore

/// In-app language choice, persisted in `UserDefaults` under `AppLanguage.storageKey`
/// (use `@AppStorage("language")` in views so they re-render on change).
enum AppLanguage: String, CaseIterable {
    case system, en, fr

    static let storageKey = "language"

    /// Currently selected language (read at call time).
    static var current: AppLanguage {
        AppLanguage(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .system
    }

    /// Concrete `.lproj` code (`en` or `fr`) to read strings from.
    var resolvedCode: String {
        switch self {
        case .en: return "en"
        case .fr: return "fr"
        case .system:
            let preferred = Bundle.preferredLocalizations(from: ["en", "fr"], forPreferences: Locale.preferredLanguages)
            return preferred.first ?? "en"
        }
    }
}

private func lprojBundle(_ code: String) -> Bundle? {
    Bundle.main.path(forResource: code, ofType: "lproj").flatMap(Bundle.init(path:))
}

/// Looks up `key` in the selected language, falling back to `en`, then to the key itself.
func L(_ key: String) -> String {
    let missing = "\u{0}missing"
    for code in [AppLanguage.current.resolvedCode, "en"] {
        if let value = lprojBundle(code)?.localizedString(forKey: key, value: missing, table: "Localizable"),
           value != missing {
            return value
        }
    }
    return key
}

/// `key` in the language `code` ("en", "fr"), whatever the app's choice: the `xside` tool's
/// answers are in English.
func L(_ key: String, language code: String) -> String {
    let missing = "\u{0}missing"
    for c in [code, "en"] {
        if let value = lprojBundle(c)?.localizedString(forKey: key, value: missing, table: "Localizable"), value != missing {
            return value
        }
    }
    return key
}

/// Formatted variant: `L("popover.expires.days", 3)`.
func L(_ key: String, _ args: CVarArg...) -> String {
    let code = AppLanguage.current.resolvedCode
    return String(format: L(key), locale: Locale(identifier: code), arguments: args)
}

extension XSideError {
    /// One friendly message per case. Payloads are technical and never shown, except the iOS version
    /// and why an archive was refused (in English: it's for bug reports).
    var localizedMessage: String {
        switch self {
        case .xcodeMissing: return L("error.xcodeMissing")
        case .xcodeNotSignedIn: return L("error.xcodeNotSignedIn")
        case .noSigningIdentity: return L("error.noSigningIdentity")
        case .appIDLimitReached: return L("error.appIDLimitReached")
        case .deviceUnavailable: return L("error.deviceUnavailable")
        case .deviceLocked: return L("error.deviceLocked")
        case .developerModeDisabled: return L("error.developerModeDisabled")
        case .maxAppsReached: return L("error.maxAppsReached")
        case .appRemovedFromDevice: return L("error.appRemovedFromDevice")
        case .unsafeBackupPaths: return L("error.unsafeBackupPaths")
        case .encryptedIPA: return L("error.encryptedIPA")
        case .invalidIPA(let reason): return L("error.invalidIPA", reason)
        case .provisioningFailed: return L("error.provisioningFailed")
        case .installFailed: return L("error.installFailed")
        case .uninstallFailed: return L("error.uninstallFailed")
        case .commandFailed: return L("error.commandFailed")
        case .recordNotFound: return L("error.recordNotFound")
        case .profileNotRenewed: return L("error.profileNotRenewed")
        case .xcodeTooOld(let deviceOS): return L("error.xcodeTooOld", deviceOS)
        case .xcodeNeedsBetaForMac: return L("error.xcodeNeedsBetaForMac")
        case .timedOut(let tool): return L("error.timedOut", tool)
        case .invalidBundleID(let id): return L("error.invalidBundleID", id)
        }
    }
}

/// Friendly message for any error: `XSideError` cases have their own text, anything else is generic.
func localizedMessage(_ error: any Error) -> String {
    (error as? XSideError)?.localizedMessage ?? L("error.generic")
}

/// Message for a persisted `Installation.lastErrorKey` (an `XSideError.key`), shown on an app row.
/// An unreachable device gets the network hint (isolating networks, CoreDeviceError 4016).
func localizedRowError(key: String) -> String {
    if key == "deviceUnavailable" { return L("popover.unreachableHint") }
    if key == "xcodeTooOld" { return L("error.xcodeTooOld.short") }
    if key == "invalidBundleID" { return L("error.invalidBundleID.short") }
    if key == "timedOut" { return L("error.timedOut", "Xcode") } // the key doesn't keep the tool
    let lookup = "error.\(key)"
    let text = L(lookup)
    return text == lookup ? L("error.generic") : text
}

/// Locale matching the in-app language, for dates.
/// "62 %" in French, "62%" in English: a whole percentage in the app's language.
func percentText(_ percent: Int) -> String {
    (Double(percent) / 100).formatted(.percent.precision(.fractionLength(0)).locale(appLocale))
}

var appLocale: Locale { Locale(identifier: AppLanguage.current.resolvedCode) }
