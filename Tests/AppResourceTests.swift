import Foundation
import XCTest

final class AppResourceTests: XCTestCase {
    func testProvisioningProfileEntitlementResolutionForResignedIPAs() throws {
        // Simulate CMS-wrapped embedded.mobileprovision rewritten by a sideload signer with wildcard keychain group
        let xml = """
        CMS_BINARY_HEADER<?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>ApplicationIdentifierPrefix</key>
            <array><string>ABCDE12345</string></array>
            <key>Entitlements</key>
            <dict>
                <key>application-identifier</key>
                <string>ABCDE12345.dev.voket.Voket.XYZ99</string>
                <key>com.apple.security.application-groups</key>
                <array><string>group.dev.voket.Voket.XYZ99</string></array>
                <key>keychain-access-groups</key>
                <array><string>ABCDE12345.*</string></array>
            </dict>
        </dict>
        </plist>CMS_TRAILING_SIGNATURE
        """.data(using: .utf8)!

        let hostResolved = try XCTUnwrap(
            BundleEntitlements.parseProvisioningProfile(xml, bundleIdentifier: "dev.voket.Voket.XYZ99")
        )
        let extResolved = try XCTUnwrap(
            BundleEntitlements.parseProvisioningProfile(xml, bundleIdentifier: "dev.voket.Voket.XYZ99.Keyboard")
        )
        XCTAssertEqual(hostResolved.appGroupID, "group.dev.voket.Voket.XYZ99")
        XCTAssertEqual(hostResolved.keychainAccessGroup, "ABCDE12345.dev.voket.Voket.XYZ99.shared")
        // Host app and Keyboard extension MUST converge on identical App Group & Keychain Access Group
        XCTAssertEqual(hostResolved, extResolved)
        // Entry-level lossless round-trip for row-based vocabulary list UI
        let rows = VoketSettings.parseVocabularyEntries("SwiftPM\n压某 -> YAML\nVoket, SwiftPM")
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0], VocabularyEntry(wrong: "", right: "SwiftPM"))
        XCTAssertEqual(rows[1], VocabularyEntry(wrong: "压某", right: "YAML"))
        XCTAssertTrue(rows[1].isMapping)
        XCTAssertEqual(rows[2], VocabularyEntry(wrong: "", right: "Voket"))
        let roundTrip = VoketSettings.serializeVocabularyEntries(rows)
        XCTAssertEqual(roundTrip, "SwiftPM\n压某 -> YAML\nVoket")
        XCTAssertEqual(VoketSettings.parseVocabulary(roundTrip).asrTerms, ["SwiftPM", "YAML", "Voket"])
        XCTAssertEqual(VoketSettings.parseVocabulary(roundTrip).mappings, [VocabularyMapping(wrong: "压某", right: "YAML")])
    }

    func testLocalizationTablesParityFormatSpecifiersAndIntegrity() throws {
        let enBundle = try XCTUnwrap(VoketL10n.bundle(forLanguageCode: "en"), "Missing en.lproj in bundle")
        let zhBundle = try XCTUnwrap(VoketL10n.bundle(forLanguageCode: "zh-Hans"), "Missing zh-Hans.lproj in bundle")

        let enURL = try XCTUnwrap(enBundle.url(forResource: "Localizable", withExtension: "strings"))
        let zhURL = try XCTUnwrap(zhBundle.url(forResource: "Localizable", withExtension: "strings"))

        let enDict = try XCTUnwrap(NSDictionary(contentsOf: enURL) as? [String: String])
        let zhDict = try XCTUnwrap(NSDictionary(contentsOf: zhURL) as? [String: String])

        XCTAssertGreaterThan(enDict.count, 100)
        XCTAssertEqual(Set(enDict.keys), Set(zhDict.keys), "en and zh-Hans Localizable.strings keys must match 1:1")

        let specifierRegex = try NSRegularExpression(pattern: "%(?:[0-9]+\\$)?(?:[0-9]*\\.[0-9]+)?[@df]")
        func extractSpecifiers(_ text: String) -> [String] {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            return specifierRegex.matches(in: text, range: range).compactMap { match in
                Range(match.range, in: text).map { String(text[$0]) }
            }
        }

        for key in enDict.keys.sorted() {
            let enVal = try XCTUnwrap(enDict[key])
            let zhVal = try XCTUnwrap(zhDict[key])
            XCTAssertFalse(enVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty en value for \(key)")
            XCTAssertFalse(zhVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty zh-Hans value for \(key)")
            XCTAssertEqual(
                extractSpecifiers(enVal),
                extractSpecifiers(zhVal),
                "Format specifiers mismatch for key \(key): en='\(enVal)' vs zh='\(zhVal)'"
            )
            XCTAssertFalse(enVal.contains("—") || enVal.contains("–"), "Avoid dashes in en copy for \(key)")
            XCTAssertFalse(zhVal.contains("—") || zhVal.contains("–"), "Avoid dashes in zh-Hans copy for \(key)")
            let hasCJK = enVal.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
            XCTAssertFalse(hasCJK, "Unexpected CJK character in en translation for \(key): \(enVal)")
        }

        // Spot check both languages resolve properly through VoketL10n
        XCTAssertEqual(VoketL10n.tr("app.status.ready", languageCode: "en"), "Ready")
        XCTAssertEqual(VoketL10n.tr("app.status.ready", languageCode: "zh-Hans"), "已就绪")
        XCTAssertEqual(VoketL10n.tr("mode.short.twostage", languageCode: "en"), "2-Step")
        XCTAssertEqual(VoketL10n.tr("mode.short.twostage", languageCode: "zh-Hans"), "两段")
        XCTAssertEqual(VoketL10n.tr("keyboard.action.retry", languageCode: "en"), "Retry")
        XCTAssertEqual(VoketL10n.tr("keyboard.action.retry", languageCode: "zh-Hans"), "重试")
        XCTAssertEqual(VoketL10n.tr("keyboard.action.cancel", languageCode: "en"), "Cancel")
        XCTAssertEqual(VoketL10n.tr("keyboard.action.cancel", languageCode: "zh-Hans"), "取消")

        // Verify legacy pricing estimator also recognizes localized English provider summaries
        let enBailianEntry = DictationHistoryEntry(
            providerSummary: "Bailian Live Stream",
            audioSeconds: 10.0,
            asrMs: 180,
            cleanupMs: 0,
            totalMs: 180,
            rawTranscript: "hello world",
            finalText: "hello world"
        )
        XCTAssertGreaterThan(ModelPricingEstimator.estimateForLegacyEntry(enBailianEntry).cny, 0.002)
        let enSiliconFlowEntry = DictationHistoryEntry(
            providerSummary: "SiliconFlow · FunAudioLLM/SenseVoiceSmall",
            audioSeconds: 5.0,
            asrMs: 120,
            cleanupMs: 0,
            totalMs: 120,
            rawTranscript: "test",
            finalText: "test"
        )
        XCTAssertEqual(ModelPricingEstimator.estimateForLegacyEntry(enSiliconFlowEntry), .zero)
    }
}
