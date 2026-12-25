import XCTest
@testable import VoiceInputMimo

/// Stub transport. GETs (health, engine status, models) answer immediately; POSTs
/// (transcription, chat completion) are held until `releaseHeld()`, so a test can
/// line up "user request in flight + another in flight" deterministically. Nothing
/// reaches the network.
final class HeldStubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var held: [HeldStubURLProtocol] = []
    private static var postCount = 0
    private static var getBody = ""
    private static var postBody = ""
    private static var urls: [String] = []

    static func reset(getBody: String, postBody: String = #"{"text":"ok"}"#) {
        lock.lock(); defer { lock.unlock() }
        held = []
        postCount = 0
        Self.getBody = getBody
        Self.postBody = postBody
        urls = []
    }

    static var requestedURLs: [String] {
        lock.lock(); defer { lock.unlock() }
        return urls
    }

    static var posts: Int {
        lock.lock(); defer { lock.unlock() }
        return postCount
    }

    static func releaseHeld() {
        lock.lock()
        let pending = held
        held = []
        let body = postBody
        lock.unlock()
        pending.forEach { $0.respond(body) }
    }

    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.urls.append(request.url?.absoluteString ?? "")
        let status = Self.getBody
        Self.lock.unlock()
        if request.httpMethod == "GET" {
            respond(status)
            return
        }
        Self.lock.lock()
        Self.postCount += 1
        Self.held.append(self)
        Self.lock.unlock()
    }

    override func stopLoading() {
        Self.lock.lock()
        stopped = true
        Self.lock.unlock()
    }

    private func respond(_ body: String) {
        Self.lock.lock()
        let isStopped = stopped
        Self.lock.unlock()
        guard !isStopped, let url = request.url else { return }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class ASRClientCancelAndHealthTests: XCTestCase {
    private var tempDir: URL!
    private var savedArchiveFlag: Any?

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("asr-client-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // Keep test wavs out of the real recording archive.
        savedArchiveFlag = UserDefaults.standard.object(forKey: "recordingArchiveEnabled")
        UserDefaults.standard.set(false, forKey: "recordingArchiveEnabled")
    }

    override func tearDown() {
        if let savedArchiveFlag {
            UserDefaults.standard.set(savedArchiveFlag, forKey: "recordingArchiveEnabled")
        } else {
            UserDefaults.standard.removeObject(forKey: "recordingArchiveEnabled")
        }
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private static let warmStatus = #"{"state":"ready","ownership":"spawned","engine":{"asr":{"loaded":true}}}"#

    private func stubClient(engineStatus: String = warmStatus) -> ASRClient {
        HeldStubURLProtocol.reset(getBody: engineStatus)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldStubURLProtocol.self]
        return ASRClient(session: URLSession(configuration: config))
    }

    private func makeWav(_ name: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try Data(count: 3_244).write(to: url)
        return url
    }

    // MARK: - cancel() targets the user request, not the warmup

    func test_cancel_whileWarmupInFlight_cancelsUserRequest_andKeepsItsWav() throws {
        let client = stubClient()
        let userWav = try makeWav("user-job.wav")

        let userDone = expectation(description: "user completion must not fire after cancel")
        userDone.isInverted = true
        client.transcribe(wavURL: userWav) { _ in userDone.fulfill() }

        let warmupDone = expectation(description: "warmup completes")
        var warmupResult: Result<String, Error>?
        client.smokeTranscribe { result in
            warmupResult = result.map { $0.text }
            warmupDone.fulfill()
        }

        // Wait until both transcription requests are in flight, then cancel.
        let deadline = Date().addingTimeInterval(2)
        while HeldStubURLProtocol.posts < 2, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(HeldStubURLProtocol.posts, 2)
        client.cancel()
        HeldStubURLProtocol.releaseHeld()

        wait(for: [warmupDone, userDone], timeout: 2)
        if case .success(let text) = warmupResult {
            XCTAssertEqual(text, "ok")
        } else {
            XCTFail("warmup should not be cancelled by the user's cancel: \(String(describing: warmupResult))")
        }
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: userWav.path),
            "cancelled user job keeps its wav so the queue can resume it"
        )
    }

    func test_cancel_withOnlyUserRequest_stillCancelsIt() throws {
        let client = stubClient()
        let userWav = try makeWav("solo.wav")
        let done = expectation(description: "no completion after cancel")
        done.isInverted = true
        client.transcribe(wavURL: userWav) { _ in done.fulfill() }
        client.cancel()
        HeldStubURLProtocol.releaseHeld()
        wait(for: [done], timeout: 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: userWav.path))
    }

    // MARK: - Everything goes through the gateway

    func test_healthAndEngineStatus_onlyTalkToTheGateway() {
        let client = stubClient()
        let done = expectation(description: "both answered")
        done.expectedFulfillmentCount = 2
        client.health { _ in done.fulfill() }
        client.engineStatus { result in
            XCTAssertEqual((try? result.get())?.state, .ready)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(
            Set(HeldStubURLProtocol.requestedURLs),
            ["\(client.baseURL)/health", "\(client.baseURL)/v1/admin/asr/status"]
        )
    }

    // MARK: - smokeTranscribe reports cold / warm from the engine status

    private func smokeWasCold(engineStatus: String) -> Bool? {
        let client = stubClient(engineStatus: engineStatus)
        let done = expectation(description: "smoke completes")
        var wasCold: Bool?
        client.smokeTranscribe { result in
            wasCold = (try? result.get())?.wasCold
            done.fulfill()
        }
        let deadline = Date().addingTimeInterval(2)
        while HeldStubURLProtocol.posts < 1, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        HeldStubURLProtocol.releaseHeld()
        wait(for: [done], timeout: 2)
        return wasCold
    }

    func test_smoke_coldEngine_stillTranscribes_andReportsCold() {
        XCTAssertEqual(smokeWasCold(engineStatus: #"{"state":"cold","ownership":"none","engine":null}"#), true)
    }

    func test_smoke_readyEngine_reportsWarm() {
        XCTAssertEqual(smokeWasCold(engineStatus: Self.warmStatus), false)
    }

    // MARK: - decodeJSONObject requires 2xx

    private func response(_ code: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "http://127.0.0.1:4000/health")!,
                        statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
    }

    func test_decode_200JSON_isSuccess() {
        let result = ASRClient.decodeJSONObject(
            data: Data(#"{"status":"ok"}"#.utf8), response: response(200), error: nil)
        guard case .success(let json) = result else { return XCTFail("expected success") }
        XCTAssertEqual(json["status"] as? String, "ok")
    }

    func test_decode_500WithJSONBody_isFailure() {
        let result = ASRClient.decodeJSONObject(
            data: Data(#"{"detail":"model failed"}"#.utf8), response: response(500), error: nil)
        guard case .failure(let error) = result else { return XCTFail("500 must not count as healthy") }
        guard case ASRClient.ASRError.httpError(let code, let body)? = error as? ASRClient.ASRError else {
            return XCTFail("expected httpError, got \(error)")
        }
        XCTAssertEqual(code, 500)
        XCTAssertTrue(body.contains("model failed"))
    }

    func test_decode_200NonJSON_isInvalidResponse() {
        let result = ASRClient.decodeJSONObject(
            data: Data("not json".utf8), response: response(200), error: nil)
        guard case .failure(let error) = result,
              case ASRClient.ASRError.invalidResponse? = error as? ASRClient.ASRError
        else { return XCTFail("expected invalidResponse") }
    }

    func test_decode_transportError_isPassedThrough() {
        let underlying = URLError(.cannotConnectToHost)
        let result = ASRClient.decodeJSONObject(data: nil, response: nil, error: underlying)
        guard case .failure(let error) = result else { return XCTFail("expected failure") }
        XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost)
    }
}
