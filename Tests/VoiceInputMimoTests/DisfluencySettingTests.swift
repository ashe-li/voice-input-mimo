import XCTest
@testable import VoiceInputMimo

/// The cleanup is opt-in and limited to recordings whose ASR text is pasted as is.
final class DisfluencySettingTests: XCTestCase {
    private let key = "asrDisfluencyCleanup"
    private var saved: Any?

    override func setUp() {
        super.setUp()
        saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
    }

    override func tearDown() {
        if let saved {
            UserDefaults.standard.set(saved, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
        super.tearDown()
    }

    private func names(removeDisfluency: Bool) -> [String] {
        ASRClient.formFields(
            language: "auto", outputLocale: "zh-TW", mode: "quick", removeDisfluency: removeDisfluency
        ).map { $0.name }
    }

    func test_setting_isOffByDefault() {
        XCTAssertFalse(ASRClient.shared.disfluencyCleanup)
    }

    func test_onlyRawMode_asksForCleanup() {
        XCTAssertTrue(ASRClient.shouldRemoveDisfluency(enabled: true, llmWillRun: false, isPark: false))
        XCTAssertFalse(ASRClient.shouldRemoveDisfluency(enabled: false, llmWillRun: false, isPark: false))
        XCTAssertFalse(ASRClient.shouldRemoveDisfluency(enabled: true, llmWillRun: true, isPark: false))
        XCTAssertFalse(ASRClient.shouldRemoveDisfluency(enabled: true, llmWillRun: false, isPark: true))
    }

    func test_formFields_unchangedWhenOff() {
        XCTAssertEqual(names(removeDisfluency: false), ["language", "output_locale", "mode"])
    }

    func test_formFields_sendRulesWhenOn() {
        let fields = ASRClient.formFields(
            language: "auto", outputLocale: "zh-TW", mode: "quick", removeDisfluency: true
        )
        XCTAssertEqual(fields.last?.name, "disfluency")
        XCTAssertEqual(fields.last?.value, "rules")
    }

    @MainActor
    func test_settingsViewModel_roundTrip() {
        let vm = SettingsViewModel(refiner: MockRefiner())
        XCTAssertFalse(vm.asrDisfluencyCleanup)
        vm.asrDisfluencyCleanup = true
        vm.save()
        XCTAssertTrue(ASRClient.shared.disfluencyCleanup)
        XCTAssertTrue(SettingsViewModel(refiner: MockRefiner()).asrDisfluencyCleanup)
    }
}
