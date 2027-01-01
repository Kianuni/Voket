import Foundation

/// Extracts live App Group and Keychain Access Group values from `embedded.mobileprovision` so
/// self-signed / re-signed IPAs with rewritten Bundle IDs and Team IDs share data seamlessly.
public enum BundleEntitlements {
    public struct Resolved: Equatable, Sendable {
        public let appGroupID: String?
        public let keychainAccessGroup: String?
    }

    public static func hostBundleIdentifier(from bundleID: String?) -> String? {
        guard let raw = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.hasSuffix(".Keyboard") {
            return String(raw.dropLast(".Keyboard".count))
        }
        return raw
    }

    public static func parseProvisioningProfile(_ data: Data, bundleIdentifier: String?) -> Resolved? {
        guard let startRange = data.range(of: Data("<plist".utf8)),
              let endMarker = data.range(of: Data("</plist>".utf8), in: startRange.lowerBound..<data.endIndex)
        else {
            return nil
        }
        let xmlData = data.subdata(in: startRange.lowerBound..<endMarker.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any]
        else {
            return nil
        }

        let groups = (entitlements["com.apple.security.application-groups"] as? [String]) ?? []
        let concreteAppGroup = groups.first { !$0.isEmpty && !$0.contains("*") }

        let teamPrefix: String? = {
            if let prefixes = plist["ApplicationIdentifierPrefix"] as? [String],
               let first = prefixes.first, !first.isEmpty {
                return first.hasSuffix(".") ? first : "\(first)."
            }
            if let appID = entitlements["application-identifier"] as? String,
               let dot = appID.firstIndex(of: ".") {
                return String(appID[...dot])
            }
            return nil
        }()

        let keychainGroups = (entitlements["keychain-access-groups"] as? [String]) ?? []
        var resolvedKeychainGroup = keychainGroups.first { !$0.isEmpty && !$0.contains("*") }
        if resolvedKeychainGroup == nil,
           let wildcard = keychainGroups.first(where: { $0.hasSuffix(".*") }),
           let hostID = hostBundleIdentifier(from: bundleIdentifier) {
            let prefix = teamPrefix ?? String(wildcard.dropLast(1))
            resolvedKeychainGroup = "\(prefix)\(hostID).shared"
        }

        return Resolved(appGroupID: concreteAppGroup, keychainAccessGroup: resolvedKeychainGroup)
    }

    public static let current: Resolved? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url)
        else {
            return nil
        }
        return parseProvisioningProfile(data, bundleIdentifier: Bundle.main.bundleIdentifier)
    }()
}
