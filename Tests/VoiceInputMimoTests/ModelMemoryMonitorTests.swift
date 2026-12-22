import XCTest
@testable import VoiceInputMimo

final class ModelMemoryMonitorTests: XCTestCase {
    func testParseASRUsesProcessFootprintAndMLXDetails() {
        let row = ModelMemoryParser.parseASR([
            "memory": [
                "pid": 123,
                "phys_mb": NSNumber(value: 5836.0),
                "rss_mb": NSNumber(value: 512.0),
                "metal_active_mb": NSNumber(value: 2048.0),
                "metal_cache_mb": NSNumber(value: 256.0),
            ],
            "asr": ["loaded": true],
        ])

        XCTAssertEqual(row.name, "Speech model")
        XCTAssertEqual(row.state, "loaded")
        XCTAssertEqual(row.primaryMB, 5836.0)
        XCTAssertTrue(row.detail.contains("pid 123"))
        XCTAssertTrue(row.detail.contains("mlx active 2.00 GB"))
    }

    func testColdEngineIsNotLoadedRatherThanUnreachable() {
        let row = ModelMemoryParser.parseASRStatus(
            ASREngineStatus(json: ["state": "cold", "ownership": "none", "engine": NSNull()]))
        XCTAssertEqual(row.name, "Speech model")
        XCTAssertEqual(row.state, "未載入")
        XCTAssertNil(row.primaryMB)
    }

    func testReadyEngineUsesItsMemoryReport() {
        let row = ModelMemoryParser.parseASRStatus(ASREngineStatus(json: [
            "state": "ready",
            "engine": ["memory": ["phys_mb": 5836.0], "asr": ["loaded": true]],
        ]))
        XCTAssertEqual(row.state, "loaded")
        XCTAssertEqual(row.primaryMB, 5836.0)
    }

    func testStartingEngineAndMissingReportHaveTheirOwnStates() {
        func state(_ value: String) -> String {
            ModelMemoryParser.parseASRStatus(ASREngineStatus(json: ["state": value])).state
        }
        XCTAssertEqual(state("starting"), "載入中")
        XCTAssertEqual(state("stopping"), "未載入")
        XCTAssertEqual(state("ready"), "status unavailable")
    }

    // MARK: - Text model, from the gateway's /health

    private func textRow(_ llm: [String: Any]?) -> ModelMemoryRow {
        var health: [String: Any] = ["gateway": "ok"]
        if let llm { health["llm"] = llm }
        return ModelMemoryParser.parseTextModel(health: health, fallbackDetail: "http://gateway")
    }

    func testTextModelShowsNameAndStateWithoutMemory() {
        let row = textRow([
            "model": "qwen3-8b-mlx", "state": "ready", "ownership": "spawned",
            "phase": "idle", "inflight": 0, "pending": NSNull(),
        ])
        XCTAssertEqual(row, ModelMemoryRow(
            name: "Text model", state: "loaded", primaryMB: nil, detail: "qwen3-8b-mlx"))
    }

    func testTextModelStates() {
        XCTAssertEqual(textRow(["model": "m", "state": "cold"]).state, "未載入")
        XCTAssertEqual(textRow(["model": "m", "state": "stopping"]).state, "未載入")
        XCTAssertEqual(textRow(["model": "m", "state": "starting"]).state, "載入中")
        XCTAssertEqual(textRow(["model": "m", "state": "new"]).state, "status unavailable")
    }

    func testTextModelDetailShowsSwitchAndLoad() {
        let row = textRow([
            "model": "a", "state": "starting", "phase": "switching", "inflight": 2, "pending": "b",
        ])
        XCTAssertEqual(row.detail, "a · 切換模型中 · 等待切換到 b · 處理中 2")
    }

    func testTextModelWithoutLLMBlockIsUnavailable() {
        let expected = ModelMemoryRow(
            name: "Text model", state: "status unavailable", primaryMB: nil, detail: "http://gateway")
        XCTAssertEqual(textRow(nil), expected)
        XCTAssertEqual(
            ModelMemoryParser.parseTextModel(health: nil, fallbackDetail: "http://gateway"), expected)
    }

    // MARK: - refresh

    /// One body answers both GETs: the engine status and `/health`.
    private func refreshRows(llmEnabled: Bool) -> [ModelMemoryRow] {
        HeldStubURLProtocol.reset(engineStatus:
            #"{"state":"cold","engine":null,"gateway":"ok","llm":{"model":"qwen","state":"cold"}}"#)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldStubURLProtocol.self]
        let monitor = ModelMemoryMonitor(
            client: ASRClient(session: URLSession(configuration: config)),
            isLLMEnabled: { llmEnabled })
        let done = expectation(description: "rows")
        var rows: [ModelMemoryRow] = []
        monitor.refresh { rows = $0; done.fulfill() }
        wait(for: [done], timeout: 2)
        return rows
    }

    func testRefreshReadsBothModelsFromTheGatewayOnly() {
        let rows = refreshRows(llmEnabled: true)
        XCTAssertEqual(rows.map(\.name), ["Speech model", "Text model"])
        XCTAssertEqual(rows.map(\.state), ["未載入", "未載入"])
        let base = ASRClient.shared.baseURL
        XCTAssertEqual(HeldStubURLProtocol.requestedURLs,
                       ["\(base)/v1/admin/asr/status", "\(base)/health"])
    }

    func testRefreshSkipsTextModelWhenRefineIsOff() {
        XCTAssertEqual(refreshRows(llmEnabled: false).map(\.name), ["Speech model"])
    }
}
