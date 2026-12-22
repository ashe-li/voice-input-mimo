import Foundation

struct ModelMemoryRow: Equatable {
    let name: String
    let state: String
    let primaryMB: Double?
    let detail: String
}

enum ModelMemoryParser {
    /// Row for the speech model. A stopped engine is a normal state ("未載入"), so
    /// only a gateway that can't be reached is shown as unreachable (by the caller).
    static func parseASRStatus(_ status: ASREngineStatus) -> ModelMemoryRow {
        if let engine = status.engine { return parseASR(engine) }
        return ModelMemoryRow(
            name: "Speech model",
            state: status.state == .ready ? unavailable : label(for: status.state),
            primaryMB: nil,
            detail: "gateway 按需啟動"
        )
    }

    /// Row for the text model, from the `llm` block of the gateway's `/health`. The
    /// gateway doesn't report the model's memory, so that column stays empty. The
    /// block is missing when the gateway doesn't manage the LLM (or is unreachable).
    static func parseTextModel(health: [String: Any]?, fallbackDetail: String) -> ModelMemoryRow {
        guard let llm = health?["llm"] as? [String: Any], let model = llm["model"] as? String else {
            return ModelMemoryRow(
                name: "Text model", state: unavailable, primaryMB: nil, detail: fallbackDetail)
        }
        let state = (llm["state"] as? String).flatMap(ASREngineStatus.State.init(rawValue:))
        let inflight = (llm["inflight"] as? Int) ?? 0
        let detail = [
            model,
            (llm["phase"] as? String) == "switching" ? "切換模型中" : nil,
            (llm["pending"] as? String).map { "等待切換到 \($0)" },
            inflight > 0 ? "處理中 \(inflight)" : nil,
        ].compactMap { $0 }.joined(separator: " · ")
        return ModelMemoryRow(
            name: "Text model", state: label(for: state ?? .unknown), primaryMB: nil, detail: detail)
    }

    private static let unavailable = "status unavailable"

    /// Both models run under the same gateway supervisor and share its states.
    private static func label(for state: ASREngineStatus.State) -> String {
        switch state {
        case .cold, .stopping: return "未載入"
        case .starting: return "載入中"
        case .ready: return "loaded"
        case .unknown: return unavailable
        }
    }

    static func parseASR(_ json: [String: Any]) -> ModelMemoryRow {
        let memory = json["memory"] as? [String: Any] ?? [:]
        let asr = json["asr"] as? [String: Any] ?? [:]
        let loaded = (asr["loaded"] as? Bool) ?? false
        let phys = double(memory["phys_mb"])
        let rss = double(memory["rss_mb"])
        let active = double(memory["metal_active_mb"])
        let cache = double(memory["metal_cache_mb"])
        let pid = memory["pid"].map { "\($0)" } ?? "?"

        let detail = [
            "pid \(pid)",
            "rss \(formatMB(rss))",
            "mlx active \(formatMB(active))",
            "mlx cache \(formatMB(cache))",
        ].joined(separator: " · ")

        return ModelMemoryRow(
            name: "Speech model",
            state: loaded ? "loaded" : "idle / unloaded",
            primaryMB: phys,
            detail: detail
        )
    }

    static func formatMB(_ value: Double?) -> String {
        guard let value else { return "-" }
        if value >= 1024 {
            return String(format: "%.2f GB", value / 1024)
        }
        return String(format: "%.0f MB", value)
    }

    static func double(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Float { return Double(value) }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }
}

final class ModelMemoryMonitor {
    static let shared = ModelMemoryMonitor()

    private let client: ASRClient
    private let isLLMEnabled: () -> Bool

    init(
        client: ASRClient = .shared,
        isLLMEnabled: @escaping () -> Bool = { LLMRefiner.shared.isEnabled }
    ) {
        self.client = client
        self.isLLMEnabled = isLLMEnabled
    }

    func refresh(completion: @escaping ([ModelMemoryRow]) -> Void) {
        client.engineStatus { [client, isLLMEnabled] result in
            let speech = (try? result.get()).map(ModelMemoryParser.parseASRStatus)
                ?? ModelMemoryRow(
                    name: "Speech model",
                    state: "unreachable",
                    primaryMB: nil,
                    detail: client.baseURL
                )
            guard isLLMEnabled() else {
                completion([speech])
                return
            }
            client.health { health in
                let text = ModelMemoryParser.parseTextModel(
                    health: try? health.get(), fallbackDetail: client.baseURL)
                completion([speech, text])
            }
        }
    }
}
