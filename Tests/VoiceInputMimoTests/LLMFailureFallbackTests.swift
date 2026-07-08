import XCTest
@testable import VoiceInputMimo

/// Unit tests for S1.3's LLM-failure fallback: `AppDelegate.completeJob`'s
/// LLM-failure branch must archive the raw ASR text before finalizing the
/// trace, so a failed refine never loses the user's speech. `AppDelegate`
/// needs a live AppKit app to construct, so the archive + tracer sequencing
/// is extracted into `LLMFailureFallback` (same pattern as
/// `ASRFailureClassifierTests` / `LLMPrewarmTests`) and tested here directly
/// against a real `RecordingTracer` (temp-backed `TraceStore`) and an
/// in-memory `SessionArchiving` fixture.
final class LLMFailureFallbackTests: XCTestCase {

    private var tempRoot: URL!
    private var store: TraceStore!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("llm-failure-fallback-tests-\(UUID().uuidString)")
        store = TraceStore(rootDirectory: tempRoot)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    private func makeTracer(id: String = "trace-FALLBACK1") -> RecordingTracer {
        RecordingTracer(store: store, idGenerator: { id })
    }

    func testArchiveAndRecord_savesSessionWithTraceId() {
        let tracer = makeTracer()
        tracer.begin()
        let archive = FakeSessionArchive(stampToReturn: "2026-07-08T00:00:00Z")

        let stamp = LLMFailureFallback.archiveAndRecord(asr: "幫我改成 async", tracer: tracer, archive: archive)

        XCTAssertEqual(stamp, "2026-07-08T00:00:00Z")
        XCTAssertEqual(archive.calls.count, 1)
        XCTAssertEqual(archive.calls.first?.zh, "幫我改成 async")
        XCTAssertEqual(archive.calls.first?.english, "幫我改成 async")
        XCTAssertEqual(archive.calls.first?.traceId, "trace-FALLBACK1")
    }

    func testArchiveAndRecord_linksClipboardTimestampAndFinalTextOnTrace() {
        let tracer = makeTracer()
        tracer.begin()
        let archive = FakeSessionArchive(stampToReturn: "2026-07-08T00:00:00Z")

        _ = LLMFailureFallback.archiveAndRecord(asr: "raw asr text", tracer: tracer, archive: archive)

        let trace = tracer.currentTrace
        XCTAssertEqual(trace?.finalText, "raw asr text")
        XCTAssertEqual(trace?.clipboardTimestamp, "2026-07-08T00:00:00Z")
        XCTAssertEqual(trace?.logEntries.map(\.stage), [.start, .error, .archived, .injectDone])
    }

    /// `ClipboardArchive.saveSession` returns nil when the archive toggle is
    /// off or the text is empty — the fallback must still record the final
    /// text and must not call `recordClipboard` (no `.archived` stage).
    func testArchiveAndRecord_skipsClipboardLinkWhenArchiveReturnsNil() {
        let tracer = makeTracer()
        tracer.begin()
        let archive = FakeSessionArchive(stampToReturn: nil)

        let stamp = LLMFailureFallback.archiveAndRecord(asr: "text", tracer: tracer, archive: archive)

        XCTAssertNil(stamp)
        XCTAssertNil(tracer.currentTrace?.clipboardTimestamp)
        XCTAssertEqual(tracer.currentTrace?.finalText, "text")
        XCTAssertEqual(tracer.currentTrace?.logEntries.map(\.stage), [.start, .error, .injectDone])
    }

    // MARK: - Fixture

    private final class FakeSessionArchive: SessionArchiving {
        private(set) var calls: [(zh: String, english: String, traceId: String?)] = []
        let stampToReturn: String?

        init(stampToReturn: String?) {
            self.stampToReturn = stampToReturn
        }

        func saveSession(zh: String, english: String, traceId: String?) -> String? {
            calls.append((zh: zh, english: english, traceId: traceId))
            return stampToReturn
        }
    }
}
