import Foundation

/// Result of a transcribe call. requestId is propagated as `X-Request-Id` so
/// downstream LLM refiner / engine logs can grep the same id end-to-end.
struct TranscribeResult {
    let text: String
    let requestId: String
}

/// HTTP client for the local-llm-backend gateway (OpenAI-compatible /v1/audio/transcriptions).
///
/// Everything goes through `baseURL`, the gateway (default `:4000`). The gateway owns
/// the MiMo engine: it starts it for the first transcription and stops it when idle.
final class ASRClient {
    static let shared = ASRClient()

    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    var baseURL: String {
        get { UserDefaults.standard.string(forKey: "asrBaseURL") ?? "http://127.0.0.1:4000" }
        set { UserDefaults.standard.set(newValue, forKey: "asrBaseURL") }
    }

    /// "auto" | "zh" | "en"
    var language: String {
        get { UserDefaults.standard.string(forKey: "asrLanguage") ?? "auto" }
        set { UserDefaults.standard.set(newValue, forKey: "asrLanguage") }
    }

    /// "zh-TW" (default) | "none"
    var outputLocale: String {
        get { UserDefaults.standard.string(forKey: "asrOutputLocale") ?? "zh-TW" }
        set { UserDefaults.standard.set(newValue, forKey: "asrOutputLocale") }
    }

    /// Drop fillers and stutters (呃, 我我) in raw-ASR mode. Off by default.
    /// Only a preference: `shouldRemoveDisfluency` decides per recording.
    var disfluencyCleanup: Bool {
        get { UserDefaults.standard.bool(forKey: "asrDisfluencyCleanup") }
        set { UserDefaults.standard.set(newValue, forKey: "asrDisfluencyCleanup") }
    }

    /// Ask the engine for rule-based cleanup only when its output is pasted as is.
    /// The LLM modes already clean the text themselves, and a parked recording is
    /// kept verbatim for later use.
    static func shouldRemoveDisfluency(enabled: Bool, llmWillRun: Bool, isPark: Bool) -> Bool {
        enabled && !llmWillRun && !isPark
    }

    /// Text fields of the transcription form. `disfluency` is left out unless it is
    /// wanted, so the request is unchanged while the setting is off.
    static func formFields(
        language: String, outputLocale: String, mode: String, removeDisfluency: Bool
    ) -> [(name: String, value: String)] {
        let base = [
            (name: "language", value: language),
            (name: "output_locale", value: outputLocale),
            (name: "mode", value: mode),
        ]
        return removeDisfluency ? base + [(name: "disfluency", value: "rules")] : base
    }

    private var currentTask: URLSessionDataTask?

    /// `cancellable`: whether `cancel()` should target this request. User jobs are
    /// cancellable; internal probes (warmup / smoke) pass `false` so they never take
    /// over the single cancel handle from an in-flight user request.
    /// `removeDisfluency`: see `shouldRemoveDisfluency`.
    func transcribe(
        wavURL: URL,
        cancellable: Bool = true,
        removeDisfluency: Bool = false,
        onArchived: ((URL) -> Void)? = nil,
        completion: @escaping (Result<TranscribeResult, Error>) -> Void
    ) {
        let trimmed = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let url = URL(string: "\(trimmed)/v1/audio/transcriptions") else {
            completion(.failure(ASRError.invalidURL))
            return
        }

        // request_id derived from wav filename (already contains timestamp +
        // UUID from RecordingArchive) so the same id appears in:
        //   - voice-input app NSLog
        //   - engine.log / transcribe.jsonl
        //   - LLM refiner log
        let requestId = wavURL.deletingPathExtension().lastPathComponent

        let boundary = "----VoiceInputMimo-\(UUID().uuidString)"
        guard let audioData = try? Data(contentsOf: wavURL) else {
            completion(.failure(ASRError.fileReadFailed))
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.requestTimeout(audioBytes: audioData.count)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(requestId, forHTTPHeaderField: "X-Request-Id")

        var body = Data()
        let crlf = "\r\n"

        func appendField(_ name: String, _ value: String) {
            body.append("--\(boundary)\(crlf)".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\(crlf)\(crlf)".data(using: .utf8)!)
            body.append("\(value)\(crlf)".data(using: .utf8)!)
        }

        // file
        body.append("--\(boundary)\(crlf)".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(wavURL.lastPathComponent)\"\(crlf)".data(using: .utf8)!)
        body.append("Content-Type: audio/wav\(crlf)\(crlf)".data(using: .utf8)!)
        body.append(audioData)
        body.append(crlf.data(using: .utf8)!)

        // form fields
        let fields = Self.formFields(
            language: language,
            outputLocale: outputLocale,
            mode: Self.gatewayMode(audioBytes: audioData.count),
            removeDisfluency: removeDisfluency
        )
        for field in fields {
            appendField(field.name, field.value)
        }

        // close
        body.append("--\(boundary)--\(crlf)".data(using: .utf8)!)
        request.httpBody = body

        let task = session.dataTask(with: request) { data, response, error in
            // Cancelled mid-flight: the caller (RecordingJobQueue) has already
            // marked the originating job cancelled and intends to resume it
            // later. Skipping archive/remove/completion here means:
            //   1) wav file stays on disk so the resume call can re-read it
            //      (archive+remove would orphan it relative to job.wavURL),
            //   2) caller's completion handler doesn't fire, so its side
            //      effects (e.g. stopPhaseTimer in the JobRunner) don't
            //      stomp on the new in-flight segment's overlay state.
            let nsErr = error as NSError?
            if nsErr?.code == NSURLErrorCancelled {
                return
            }

            // Archive wav to retention dir (LRU: keep last N files OR <= M MB)
            let archivedURL = RecordingArchive.archive(wavURL, audioBytes: audioData.count)
            try? FileManager.default.removeItem(at: wavURL)
            if let archivedURL, let onArchived {
                DispatchQueue.main.async { onArchived(archivedURL) }
            }

            if let data, let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let text = json["text"] as? String {
                    let raw = json["raw_text"] as? String ?? "(same)"
                    NSLog("[ASRClient] [req=%@] ASR result: text='%@' raw='%@'", requestId, text, raw)
                }
            }

            if let error {
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            guard let http = response as? HTTPURLResponse else {
                DispatchQueue.main.async { completion(.failure(ASRError.invalidResponse)) }
                return
            }
            guard (200...299).contains(http.statusCode), let data else {
                let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                DispatchQueue.main.async {
                    completion(.failure(ASRError.httpError(http.statusCode, body)))
                }
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = json["text"] as? String
            else {
                DispatchQueue.main.async { completion(.failure(ASRError.invalidResponse)) }
                return
            }
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                completion(.success(TranscribeResult(text: cleaned, requestId: requestId)))
            }
        }
        if cancellable { currentTask = task }
        task.resume()
    }

    func cancel() {
        currentTask?.cancel()
        currentTask = nil
    }

    // MARK: - Request timeout

    /// Bytes per second of the recorder's 16 kHz mono 16-bit PCM WAV
    /// (see AudioRecorder settings).
    static let wavBytesPerSecond = 32_000

    /// Canonical RIFF/WAVE header size, excluded from the duration estimate.
    static let wavHeaderBytes = 44

    /// Must outlast the gateway's own `quick` budget (60 s), which covers starting
    /// a cold engine plus the transcription: giving up first would hide the
    /// gateway's answer behind a client-side timeout. The extra 15 s is headroom
    /// for the upload and for queueing behind the record-start prewarm.
    static let minRequestTimeout: TimeInterval = 75

    /// Client seconds allowed per second of audio. The engine now scales its
    /// decode cap with duration (~6 steps/s), so a long clip legitimately runs
    /// longer than 60 s: measured ~0.13 s per audio second on a natural stop,
    /// and a greedy loop that runs to the cap costs several times that. 0.75 s/s
    /// on top of the floor covers the capped worst case plus queueing behind the
    /// previous segment.
    static let requestTimeoutPerAudioSecond: TimeInterval = 0.75

    /// Hard ceiling so a hung engine still surfaces as an error eventually.
    static let maxRequestTimeout: TimeInterval = 600

    /// Approximate audio duration from the WAV byte count.
    static func estimatedAudioSeconds(audioBytes: Int) -> TimeInterval {
        let payload = max(0, audioBytes - wavHeaderBytes)
        return TimeInterval(payload) / TimeInterval(wavBytesPerSecond)
    }

    /// `/v1/audio/transcriptions` timeout scaled by audio length, so a
    /// multi-minute dictation is not cut off client-side while the engine is
    /// still (correctly) decoding the full transcript.
    static func requestTimeout(audioBytes: Int) -> TimeInterval {
        let scaled = minRequestTimeout
            + estimatedAudioSeconds(audioBytes: audioBytes) * requestTimeoutPerAudioSecond
        return min(maxRequestTimeout, max(minRequestTimeout, scaled))
    }

    /// Audio longer than this goes to the gateway as `batch` (180 s server-side
    /// budget) instead of `quick` (60 s). Both modes route to the MiMo engine,
    /// so the model is unchanged. Under GPU contention a long clip measured
    /// ~0.54 s of processing per audio second (134 s clip took 73 s), so 90 s
    /// would already sit near the 60 s quick budget; 60 s keeps the margin and
    /// matches the 60 s windows LMC sends as `batch`.
    /// Trade-off: `batch` has the lowest scheduler priority, so a long dictation
    /// can queue behind an in-flight LMC re-transcribe.
    static let batchModeThresholdSeconds: TimeInterval = 60

    /// Gateway `mode` form field for a clip of this size.
    static func gatewayMode(audioBytes: Int) -> String {
        estimatedAudioSeconds(audioBytes: audioBytes) > batchModeThresholdSeconds ? "batch" : "quick"
    }

    /// Is the gateway itself up? Says nothing about the engine, which is allowed to be cold.
    func health(completion: @escaping (Result<[String: Any], Error>) -> Void) {
        getJSON(path: "/health", completion: completion)
    }

    /// What the gateway knows about the MiMo engine. Never wakes it.
    func engineStatus(completion: @escaping (Result<ASREngineStatus, Error>) -> Void) {
        getJSON(path: "/v1/admin/asr/status", timeout: 8) { result in
            completion(result.map(ASREngineStatus.init(json:)))
        }
    }

    private func getJSON(
        path: String,
        timeout: TimeInterval = 2,
        completion: @escaping (Result<[String: Any], Error>) -> Void
    ) {
        let trimmed = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let url = URL(string: "\(trimmed)\(path)") else {
            completion(.failure(ASRError.invalidURL)); return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        session.dataTask(with: req) { data, response, error in
            let result = Self.decodeJSONObject(data: data, response: response, error: error)
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    /// Only a 2xx response whose body is a JSON object counts as success: a server
    /// answering e.g. 500 with a JSON error body must not look healthy.
    static func decodeJSONObject(
        data: Data?,
        response: URLResponse?,
        error: Error?
    ) -> Result<[String: Any], Error> {
        if let error { return .failure(error) }
        guard let http = response as? HTTPURLResponse else {
            return .failure(ASRError.invalidResponse)
        }
        guard (200...299).contains(http.statusCode) else {
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            return .failure(ASRError.httpError(http.statusCode, body))
        }
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return .failure(ASRError.invalidResponse)
        }
        return .success(json)
    }

    /// Smoke transcribe — POST a synthetic 1-second silence WAV, measure end-to-end
    /// latency. Triggers cold load if model evicted; useful as a real "is the pipeline
    /// actually fast" probe rather than just /v1/health which may be misleadingly fast.
    func smokeTranscribe(completion: @escaping (Result<(elapsedMs: Int, text: String, wasCold: Bool, jsonText: String), Error>) -> Void) {
        let wavData = Self.generateSilenceWav()
        let tempDir = FileManager.default.temporaryDirectory
        let tempURL = tempDir.appendingPathComponent("asr-smoke-\(UUID().uuidString).wav")
        do {
            try wavData.write(to: tempURL)
        } catch {
            completion(.failure(error)); return
        }
        let startedAt = Date()
        // Need to know cold/warm BEFORE transcribe — read the engine status first.
        engineStatus { [weak self] statusResult in
            let preLoaded = (try? statusResult.get())?.isWarm ?? false
            self?.transcribe(wavURL: tempURL, cancellable: false) { result in
                let elapsed = Int(Date().timeIntervalSince(startedAt) * 1000)
                try? FileManager.default.removeItem(at: tempURL)
                switch result {
                case .success(let r):
                    completion(.success((elapsedMs: elapsed, text: r.text, wasCold: !preLoaded, jsonText: r.text)))
                case .failure(let e):
                    completion(.failure(e))
                }
            }
        }
    }

    /// Build minimal 16 kHz mono PCM 16-bit WAV of `durationSec` of silence (zeros).
    /// Used by smokeTranscribe — engine is fine with silence input (returns empty text
    /// or filler), latency measurement is the goal.
    private static func generateSilenceWav(durationSec: Double = 1.0, sampleRate: Int = 16000) -> Data {
        let numSamples = Int(durationSec * Double(sampleRate))
        let dataSize = numSamples * 2   // 16-bit mono = 2 bytes/sample
        let totalSize = 36 + dataSize   // header (44 - 8) + audio data
        var data = Data()
        func u32le(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func u16le(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        data.append("RIFF".data(using: .ascii)!)
        u32le(UInt32(totalSize))
        data.append("WAVE".data(using: .ascii)!)
        data.append("fmt ".data(using: .ascii)!)
        u32le(16)                         // fmt chunk size
        u16le(1)                          // PCM
        u16le(1)                          // mono
        u32le(UInt32(sampleRate))
        u32le(UInt32(sampleRate * 2))     // byte rate (sampleRate × bytesPerSample × channels)
        u16le(2)                          // block align
        u16le(16)                         // bits per sample
        data.append("data".data(using: .ascii)!)
        u32le(UInt32(dataSize))
        data.append(Data(count: dataSize))   // silence (zeros)
        return data
    }

    enum ASRError: LocalizedError {
        case invalidURL
        case invalidResponse
        case fileReadFailed
        case httpError(Int, String)

        var errorDescription: String? {
            switch self {
            case .invalidURL: return "Invalid ASR base URL"
            case .invalidResponse: return "Invalid response from ASR server"
            case .fileReadFailed: return "Failed to read recorded WAV"
            case .httpError(let code, let body):
                return "ASR HTTP \(code): \(body.prefix(200))"
            }
        }
    }
}
