import Foundation

/// The gateway's view of the MiMo engine, from `GET /v1/admin/asr/status`.
///
/// The gateway starts the engine for the first transcription and stops it when
/// idle, so "not running" is a normal resting state here, never an error.
struct ASREngineStatus {
    enum State: String {
        case cold, starting, ready, stopping
        /// A value this build doesn't know (newer gateway).
        case unknown
    }

    let state: State
    /// The engine's own memory report; nil whenever it isn't serving.
    let engine: [String: Any]?

    init(json: [String: Any]) {
        state = (json["state"] as? String).flatMap(State.init(rawValue:)) ?? .unknown
        engine = json["engine"] as? [String: Any]
    }

    /// Whether the next transcription skips the model load. An engine the gateway
    /// merely adopted can be running with its weights released, hence the second check.
    var isWarm: Bool {
        guard state == .ready else { return false }
        return ((engine?["asr"] as? [String: Any])?["loaded"] as? Bool) ?? true
    }

    /// Text of the read-only status row in the menu.
    var menuTitle: String {
        switch state {
        case .cold, .stopping: return "狀態：未載入（錄音時自動啟動）"
        case .starting: return "狀態：載入中…"
        case .ready: return isWarm ? "狀態：已載入" : "狀態：執行中，模型未載入"
        case .unknown: return "狀態：未知"
        }
    }

    static let gatewayUnreachableMenuTitle = "狀態：gateway 連不上"
    static let unavailableMenuTitle = "狀態：無法取得引擎狀態"
}
