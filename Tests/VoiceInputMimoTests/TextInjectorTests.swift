import AppKit
import XCTest
@testable import VoiceInputMimo

/// Unit tests for S1.1's privacy fix: `TextInjector` must never archive a
/// pre-paste clipboard flagged sensitive/transient by another app (e.g. a
/// password manager). The decision is extracted into the pure
/// `shouldArchive(pasteboardTypes:)` helper so it's testable without
/// touching the real system pasteboard or `ClipboardArchive.shared`'s
/// on-disk file — `inject(_:)` itself posts real `CGEvent`s and mutates
/// `NSPasteboard.general`, so it's exercised by build + manual verification
/// rather than unit tests (same rationale as `AppDelegate`, see
/// `ASRFailureClassifierTests`).
final class TextInjectorTests: XCTestCase {

    /// Sourced from `TextInjector.sensitiveMarkers` directly (internal for
    /// tests) rather than a duplicated literal list, so this suite can't
    /// drift out of sync with the marker set it's asserting against.
    private let allSensitiveMarkers: [NSPasteboard.PasteboardType] = Array(TextInjector.sensitiveMarkers)

    // MARK: - Pure gate

    func testShouldArchiveRejectsEachSensitiveMarkerIndividually() {
        for marker in allSensitiveMarkers {
            let types: [NSPasteboard.PasteboardType] = [.string, marker]
            XCTAssertFalse(
                TextInjector.shouldArchive(pasteboardTypes: types),
                "marker \(marker.rawValue) must block archiving"
            )
        }
    }

    func testShouldArchiveAllowsPlainString() {
        XCTAssertTrue(TextInjector.shouldArchive(pasteboardTypes: [.string]))
    }

    func testShouldArchiveAllowsEmptyTypes() {
        XCTAssertTrue(TextInjector.shouldArchive(pasteboardTypes: []))
    }

    // MARK: - Toggle permutations must not affect the sensitivity gate

    /// The 4 UserDefaults toggles documented on `TextInjector` (skipIMESwitch,
    /// skipClipboardRestore, markPasteboardTransient, clipboardArchiveEnabled)
    /// gate IME switching / restore / outgoing markers / the archive's own
    /// enabled check — none of them are inputs to `shouldArchive`. This test
    /// sweeps all 16 combinations and asserts the gate's verdict never
    /// changes, guarding against a future refactor that accidentally threads
    /// a toggle into the sensitivity check (e.g. skipping it because
    /// `markPasteboardTransient` is already true).
    func testSensitivityGateUnaffectedByToggleCombinations() {
        let keys = ["skipIMESwitch", "skipClipboardRestore", "markPasteboardTransient", "clipboardArchiveEnabled"]
        let defaults = UserDefaults.standard
        let originalValues = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, original) in zip(keys, originalValues) {
                if let original {
                    defaults.set(original, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }

        for combo in 0..<16 {
            for (bit, key) in keys.enumerated() {
                defaults.set((combo >> bit) & 1 == 1, forKey: key)
            }

            XCTAssertFalse(
                TextInjector.shouldArchive(pasteboardTypes: [.string, allSensitiveMarkers[0]]),
                "combo \(combo): sensitive clipboard must stay blocked"
            )
            XCTAssertTrue(
                TextInjector.shouldArchive(pasteboardTypes: [.string]),
                "combo \(combo): plain clipboard must stay archivable"
            )
        }
    }
}
