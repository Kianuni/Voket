import Foundation

/// Lightweight, target-safe localization helper shared across `Voket.app`, `VoketKeyboard.appex`, and unit test bundles.
public enum VoketL10n {
    private final class BundleToken {}

    public static let resourceBundle: Bundle = Bundle(for: BundleToken.self)

    public static func tr(_ key: String) -> String {
        resourceBundle.localizedString(forKey: key, value: nil, table: "Localizable")
    }

    public static func tr(_ key: String, _ args: CVarArg...) -> String {
        let format = tr(key)
        return String(format: format, locale: Locale.current, arguments: args)
    }

    /// Loads a specific `.lproj` bundle directly (used in unit tests to verify every key in both `en` and `zh-Hans`).
    public static func bundle(forLanguageCode code: String) -> Bundle? {
        guard let path = resourceBundle.path(forResource: code, ofType: "lproj") else {
            return nil
        }
        return Bundle(path: path)
    }

    public static func tr(_ key: String, languageCode: String) -> String {
        guard let langBundle = bundle(forLanguageCode: languageCode) else {
            return key
        }
        return langBundle.localizedString(forKey: key, value: nil, table: "Localizable")
    }
}
