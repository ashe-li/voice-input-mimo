import XCTest
@testable import VoiceInputMimo

final class ASREngineStatusTests: XCTestCase {
    private func status(_ state: String, loaded: Bool? = nil) -> ASREngineStatus {
        let engine: Any = loaded.map { ["asr": ["loaded": $0]] } ?? NSNull()
        return ASREngineStatus(json: ["state": state, "ownership": "spawned", "engine": engine])
    }

    func test_cold_isANormalState_notAnError() {
        XCTAssertEqual(status("cold").state, .cold)
        XCTAssertNil(status("cold").engine)
        XCTAssertFalse(status("cold").isWarm)
        XCTAssertEqual(status("cold").menuTitle, "狀態：未載入（錄音時自動啟動）")
    }

    func test_ready_isWarm() {
        XCTAssertTrue(status("ready", loaded: true).isWarm)
        XCTAssertTrue(status("ready").isWarm, "state alone decides when the engine report is missing")
        XCTAssertEqual(status("ready", loaded: true).menuTitle, "狀態：已載入")
    }

    func test_ready_withWeightsReleased_isNotWarm() {
        XCTAssertFalse(status("ready", loaded: false).isWarm)
        XCTAssertEqual(status("ready", loaded: false).menuTitle, "狀態：執行中，模型未載入")
    }

    func test_transitionalAndUnknownStates() {
        XCTAssertEqual(status("starting").menuTitle, "狀態：載入中…")
        XCTAssertEqual(status("stopping").menuTitle, status("cold").menuTitle)
        XCTAssertEqual(status("something-new").state, .unknown)
        XCTAssertEqual(ASREngineStatus(json: [:]).state, .unknown)
    }
}
