import XCTest
@testable import VoiceInputMimo

/// The Settings buttons share one `LLMRefiner` with dictation. Pressing them must
/// neither cancel the dictation refine nor take over its cancel handle.
@MainActor
final class SettingsTestDuringDictationTests: XCTestCase {
    /// `SettingsViewModel.save()` writes these through the real refiner.
    private static let llmKeys = [
        "llmEnabled", "llmAPIBaseURL", "llmAPIKey", "llmModel", "claudeCodeModeEnabled",
        "structureModeEnabled", "contextAwareModeEnabled", "claudeCodeSuffix",
    ]
    private var savedDefaults: [String: Any] = [:]

    override func setUp() async throws {
        for key in Self.llmKeys {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() async throws {
        for key in Self.llmKeys {
            UserDefaults.standard.set(savedDefaults[key], forKey: key)
        }
    }

    private func stubRefiner() -> LLMRefiner {
        HeldStubURLProtocol.reset(
            getBody: #"{"data":[{"id":"m"}]}"#,
            postBody: #"{"choices":[{"message":{"content":"ok"}}]}"#
        )
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldStubURLProtocol.self]
        let refiner = LLMRefiner(session: URLSession(configuration: config))
        refiner.scheduleRetryAfter = { _, _ in }
        return refiner
    }

    private func dictate(_ refiner: LLMRefiner, completion: @escaping (Result<String, Error>) -> Void) {
        refiner.refine("聽寫內容", mode: .refine, force: true, capturedContext: nil, completion: completion)
    }

    private func spin(until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(2)
        while !done(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(done(), "timed out")
    }

    func test_probeLLM_duringRefine_letsTheRefineFinish() {
        let refiner = stubRefiner()
        let settings = SettingsViewModel(refiner: refiner)
        var refined: String?
        dictate(refiner) { refined = try? $0.get() }
        spin { HeldStubURLProtocol.posts == 1 }

        settings.probeLLM()
        spin { settings.llmProbeStatus == .success("✅ 1 model(s): m") }
        HeldStubURLProtocol.releaseHeld()

        spin { refined != nil }
        XCTAssertEqual(refined, "ok")
    }

    /// Cancel after both requests were sent: the dictation stops, the test answers.
    func test_settingsTest_duringRefine_cancelStillHitsTheDictation() {
        let refiner = stubRefiner()
        let settings = SettingsViewModel(refiner: refiner)
        var dictationAnswered = false
        dictate(refiner) { _ in dictationAnswered = true }
        spin { HeldStubURLProtocol.posts == 1 }
        settings.test()
        spin { HeldStubURLProtocol.posts == 2 }

        refiner.cancel()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        HeldStubURLProtocol.releaseHeld()

        spin { settings.generalStatus == .success("OK: ok") }
        XCTAssertFalse(dictationAnswered)
    }

    /// Both held behind the warmup, both sent, then Fn cancels: the test was sent
    /// last and used to own the cancel handle.
    func test_settingsTest_whileDictationWaitsForWarmUp_cancelAfterSendHitsTheDictation() {
        let refiner = stubRefiner()
        let settings = SettingsViewModel(refiner: refiner)
        var dictationAnswered = false
        refiner.warmUpDidStart()
        dictate(refiner) { _ in dictationAnswered = true }
        settings.test()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(HeldStubURLProtocol.posts, 0, "both wait for the warmup")
        refiner.warmUpDidFinish()
        spin { HeldStubURLProtocol.posts == 2 }

        refiner.cancel()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        HeldStubURLProtocol.releaseHeld()

        spin { settings.generalStatus == .success("OK: ok") }
        XCTAssertFalse(dictationAnswered)
    }

    /// Fn cancels while both still wait: only the test may be sent afterwards.
    func test_cancelWhileBothWaitForWarmUp_dropsOnlyTheDictation() {
        let refiner = stubRefiner()
        let settings = SettingsViewModel(refiner: refiner)
        var dictationAnswered = false
        refiner.warmUpDidStart()
        dictate(refiner) { _ in dictationAnswered = true }
        settings.test()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        refiner.cancel()
        refiner.warmUpDidFinish()
        spin { HeldStubURLProtocol.posts == 1 }
        HeldStubURLProtocol.releaseHeld()

        spin { settings.generalStatus == .success("OK: ok") }
        XCTAssertFalse(dictationAnswered)
        XCTAssertEqual(HeldStubURLProtocol.posts, 1)
    }
}
