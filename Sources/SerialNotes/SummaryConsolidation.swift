import Foundation
@preconcurrency import FoundationModels

/// Outcome of one on-device model request.
///
/// The distinction this type exists to preserve: a request that **succeeded
/// with no content** is not the same as one that **never produced content**.
/// An empty action list the model deliberately returned is authoritative — it
/// means "nothing was committed to in this meeting". A request that timed out
/// or overflowed produced no opinion at all. Collapsing both into `[]`, as the
/// summarizer used to, makes the consolidation step unable to tell whether the
/// model rejected every candidate or simply never answered — and the old code
/// resolved that ambiguity by restoring the candidates the model may well have
/// rejected on purpose.
enum ModelRequestOutcome<Value: Sendable>: Sendable {
    case success(Value)
    case failure(ModelRequestFailure)

    var succeeded: Bool {
        if case .success = self { return true }
        return false
    }

    var value: Value? {
        if case .success(let value) = self { return value }
        return nil
    }

    /// Transform a successful payload, preserving the success/failure
    /// distinction. Sanitization must not turn a failure into an empty success.
    func map<Other: Sendable>(_ transform: (Value) -> Other) -> ModelRequestOutcome<Other> {
        switch self {
        case .success(let value): .success(transform(value))
        case .failure(let failure): .failure(failure)
        }
    }
}

/// Why a model request produced nothing. Kept coarse on purpose: these are the
/// distinctions the summarizer acts on today. Finer-grained reporting belongs
/// with the diagnostics work, not here.
enum ModelRequestFailure: Sendable, Equatable {
    /// The caller's deadline elapsed. The request itself may still be running.
    case timedOut
    /// The assembled request did not fit the model's context window.
    case contextWindowExceeded
    /// The model declined the content. Structured requests on ordinary
    /// personal conversation hit this deterministically, so it is recovered by
    /// asking again as plain text, never by retrying the same request.
    case refused
    /// Anything else: decoding failure, assets unavailable, rate limiting,
    /// cancellation, or an error class this OS version introduced.
    case other

    init(_ error: any Error) {
        // Our own caller-side deadline, not the model's.
        if error is TimeoutError {
            self = .timedOut
            return
        }

        // The macOS 27 SDK replaced `LanguageModelSession.GenerationError` with
        // `LanguageModelError` (the old enum is deprecated, not removed, so both
        // can arrive). The type only exists in that SDK, so the check is gated
        // at compile time for release builds made against the macOS 26 SDK.
        #if canImport(FoundationModels, _version: 2.0)
        if #available(macOS 27.0, *) {
            if let modelError = error as? LanguageModelError {
                switch modelError {
                case .contextSizeExceeded:
                    self = .contextWindowExceeded
                case .refusal, .guardrailViolation:
                    self = .refused
                case .timeout:
                    // The model gave up on its own, which is still a timeout as
                    // far as the section decision is concerned.
                    self = .timedOut
                default:
                    self = .other
                }
                return
            }
        }
        #endif

        if let generation = error as? LanguageModelSession.GenerationError {
            switch generation {
            case .exceededContextWindowSize:
                self = .contextWindowExceeded
            case .refusal, .guardrailViolation:
                self = .refused
            default:
                // Deliberately not enumerated: the error enum gains cases across
                // OS releases, and every one of them means the same thing here.
                self = .other
            }
            return
        }
        self = .other
    }
}

/// Pure decision layer for the summarizer's map-reduce stages.
///
/// Both rules below answer the same question — *may we present this section as
/// a whole-meeting result?* — and both answer "no" by omitting the section
/// rather than shipping something that merely looks complete. The transcript on
/// disk is always the source of truth, so an absent summary costs the user far
/// less than a summary that silently covers three of five chunks, or an action
/// list that resurrects commitments the meeting explicitly cancelled.
enum SummaryConsolidation {

    /// Decide the final action list.
    ///
    /// - Parameters:
    ///   - candidates: deduplicated map-stage candidates, **not yet capped**, in
    ///     transcript order.
    ///   - anyChunkFailed: true if any map request failed, i.e. some of the
    ///     meeting was never seen by the model.
    ///   - consolidation: the reduce request's outcome, or nil when consolidation
    ///     was not attempted (fewer than two candidates — nothing to merge).
    ///   - maxItems: the user-facing cap.
    static func finalActionItems(
        candidates: [ActionItem],
        anyChunkFailed: Bool,
        consolidation: ModelRequestOutcome<[ActionItem]>?,
        maxItems: Int
    ) -> [ActionItem] {
        // Incomplete source coverage: the successful chunks are not a
        // whole-meeting action list and must not be presented as one.
        guard !anyChunkFailed else { return [] }

        guard let consolidation else {
            // Nothing to consolidate (0 or 1 candidate). Coverage is complete.
            return Array(candidates.prefix(maxItems))
        }

        switch consolidation {
        case .success(let consolidated):
            // Authoritative — including when it is empty. The model saw every
            // candidate and returned this list; restoring the candidates it
            // dropped would undo exactly the judgement we asked it to make.
            return Array(consolidated.prefix(maxItems))

        case .failure:
            // No final-decision judgement is available. The deduplicated
            // candidates still cover the whole meeting, so they are usable only
            // while they fit without truncation — trimming them would silently
            // drop late commitments, which is the failure mode this ordering
            // exists to prevent.
            guard candidates.count <= maxItems else { return [] }
            return candidates
        }
    }

    /// Decide the final summary bullets. Same shape as `finalActionItems`.
    ///
    /// - Parameters:
    ///   - intermediate: per-chunk bullets in transcript order, already sanitized.
    ///   - anyChunkFailed: true if any map request failed.
    ///   - reduce: the reduce request's outcome, or nil when it was not attempted.
    ///   - maxBullets: the user-facing cap.
    static func finalSummaryBullets(
        intermediate: [String],
        anyChunkFailed: Bool,
        reduce: ModelRequestOutcome<[String]>?,
        maxBullets: Int
    ) -> [String] {
        guard !anyChunkFailed else { return [] }
        guard !intermediate.isEmpty else { return [] }

        guard let reduce else {
            return Array(intermediate.prefix(maxBullets))
        }

        switch reduce {
        case .success(let reduced):
            // An empty reduce is a real answer about a transcript with nothing
            // summary-worthy in it.
            return Array(reduced.prefix(maxBullets))

        case .failure:
            // The per-chunk bullets cover the whole meeting, but only while they
            // fit. Taking the first six of twenty would be a summary of the
            // meeting's opening, labelled as a summary of the meeting.
            guard intermediate.count <= maxBullets else { return [] }
            return intermediate
        }
    }
}
