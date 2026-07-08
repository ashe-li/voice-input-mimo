import Foundation

/// Minimal surface of `ClipboardArchive.saveSession` needed by
/// `LLMFailureFallback`, so tests can substitute an in-memory fixture
/// instead of the real file-backed singleton.
protocol SessionArchiving {
    @discardableResult
    func saveSession(zh: String, english: String, traceId: String?) -> String?
}

extension ClipboardArchive: SessionArchiving {}

/// Pure archive+tracer sequencing for `AppDelegate.completeJob`'s LLM-failure
/// branch, extracted so it's unit-testable without standing up the AppKit
/// app (paste/inject stays in `AppDelegate`, which owns `NSPasteboard` /
/// `CGEvent` — same rationale as `ASRFailureClassifier`). Before this fix,
/// the LLM-failure branch finalized the trace without archiving the ASR
/// text at all: if the user's next action lost the pasted text (e.g.
/// overwrote the clipboard before reading it), the raw transcript was gone
/// with no recovery path. Mirrors the sequencing the success paths
/// (`completeWithEnglish`, `completeWithoutTranslation`) already use:
/// archive the ASR text as a session entry, then link the archive's
/// timestamp back onto the trace.
enum LLMFailureFallback {
    /// Records the error, archives `asr` as a session entry, links the
    /// resulting clipboard timestamp onto the trace, and records `asr` as
    /// the final text. Callers still own `finalize()` + the actual paste.
    @discardableResult
    static func archiveAndRecord(
        asr: String,
        tracer: RecordingTracer,
        archive: SessionArchiving
    ) -> String? {
        tracer.recordError("LLM failed")
        let stamp = archive.saveSession(zh: asr, english: asr, traceId: tracer.currentTrace?.id)
        if let stamp {
            tracer.recordClipboard(timestamp: stamp)
        }
        tracer.recordFinal(asr)
        return stamp
    }
}
