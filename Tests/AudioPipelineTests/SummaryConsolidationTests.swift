import Foundation
import Testing
@preconcurrency import FoundationModels

@testable import SerialNotes

/// The summarizer's map-reduce used to collapse "the model returned nothing"
/// and "the request never answered" into the same empty array, then resolve the
/// ambiguity by restoring the pre-consolidation candidates. That made two
/// distinct failures user-visible:
///
///  * a consolidation that legitimately rejected every candidate had all of them
///    put back, including tasks the meeting had explicitly cancelled;
///  * a summary whose middle chunks failed still shipped, looking complete.
///
/// It also applied the 12-item cap *before* consolidation, so a chatty opening
/// could fill every slot before the model saw the commitments made at the end.
@Suite("Summary consolidation")
struct SummaryConsolidationTests {

    private func items(_ names: String...) -> [ActionItem] {
        names.map { ActionItem(task: $0, owner: nil) }
    }

    // MARK: Action items — the empty-vs-failed distinction

    @Test("A successful empty consolidation is authoritative and stays empty")
    func successfulEmptyConsolidationIsHonored() {
        let candidates = items("Explore vendor A", "Explore vendor B", "Cancelled: migrate DB")
        let result = SummaryConsolidation.finalActionItems(
            candidates: candidates,
            anyChunkFailed: false,
            consolidation: .success([]),
            maxItems: 12
        )
        // The model saw all three and returned none. Restoring them would undo
        // exactly the judgement we asked for.
        #expect(result.isEmpty)
    }

    @Test("A consolidation that drops some candidates does not get them back")
    func consolidationDropsAreRespected() {
        let candidates = items("Draft the RFC", "Actually, skip the RFC", "Ship the fix")
        let result = SummaryConsolidation.finalActionItems(
            candidates: candidates,
            anyChunkFailed: false,
            consolidation: .success(items("Ship the fix")),
            maxItems: 12
        )
        #expect(result == items("Ship the fix"))
    }

    @Test("A failed consolidation falls back only when the candidates fit uncut")
    func failedConsolidationFallsBackWhenItFits() {
        let candidates = items("A", "B", "C")
        let result = SummaryConsolidation.finalActionItems(
            candidates: candidates,
            anyChunkFailed: false,
            consolidation: .failure(.timedOut),
            maxItems: 12
        )
        // Complete coverage preserved, so this is honest — just unconsolidated.
        #expect(result == candidates)
    }

    @Test("A failed consolidation omits the section rather than truncating candidates")
    func failedConsolidationOmitsRatherThanTruncate() {
        let candidates = (1...20).map { ActionItem(task: "task \($0)", owner: nil) }
        let result = SummaryConsolidation.finalActionItems(
            candidates: candidates,
            anyChunkFailed: false,
            consolidation: .failure(.other),
            maxItems: 12
        )
        // Keeping the first 12 would silently drop the last 8 — the late
        // commitments. Omitting is the honest outcome.
        #expect(result.isEmpty)
    }

    @Test("Every failure kind behaves the same way at this layer")
    func allFailureKindsOmitWhenOversized() {
        let candidates = (1...20).map { ActionItem(task: "task \($0)", owner: nil) }
        for failure: ModelRequestFailure in [.timedOut, .contextWindowExceeded, .other] {
            let result = SummaryConsolidation.finalActionItems(
                candidates: candidates,
                anyChunkFailed: false,
                consolidation: .failure(failure),
                maxItems: 12
            )
            #expect(result.isEmpty, "failure \(failure) should omit")
        }
    }

    // MARK: Action items — coverage

    @Test("A failed map chunk omits the section entirely")
    func failedChunkOmitsSection() {
        let result = SummaryConsolidation.finalActionItems(
            candidates: items("From the chunks that did work"),
            anyChunkFailed: true,
            consolidation: .success(items("Consolidated anyway")),
            maxItems: 12
        )
        // Part of the meeting was never seen. Whatever the reduce said, this is
        // not a whole-meeting action list.
        #expect(result.isEmpty)
    }

    @Test("Skipped consolidation still caps and preserves order")
    func skippedConsolidationCaps() {
        let candidates = (1...5).map { ActionItem(task: "task \($0)", owner: nil) }
        let result = SummaryConsolidation.finalActionItems(
            candidates: candidates,
            anyChunkFailed: false,
            consolidation: nil,
            maxItems: 3
        )
        #expect(result.map(\.task) == ["task 1", "task 2", "task 3"])
    }

    // MARK: Action items — cap ordering

    @Test("Late commitments survive a chatty opening")
    func lateCommitmentsSurviveEarlyCandidates() {
        // 12 exploratory candidates from the first chunk, then the two real
        // commitments from the end of the meeting. Under the old ordering the
        // cap was applied here, so items 13 and 14 never reached the model.
        var candidates = (1...12).map { ActionItem(task: "maybe explore option \($0)", owner: nil) }
        candidates.append(ActionItem(task: "Sarah ships the migration Friday", owner: "Sarah"))
        candidates.append(ActionItem(task: "Raj books the retro", owner: "Raj"))

        // The model, having seen all 14, keeps the two real ones.
        let consolidated = items("Sarah ships the migration Friday", "Raj books the retro")
        let result = SummaryConsolidation.finalActionItems(
            candidates: candidates,
            anyChunkFailed: false,
            consolidation: .success(consolidated),
            maxItems: 12
        )
        #expect(result.map(\.task).contains("Sarah ships the migration Friday"))
        #expect(result.map(\.task).contains("Raj books the retro"))
        #expect(result.count == 2)
    }

    // MARK: Summary bullets

    @Test("A successful empty reduce stays empty")
    func successfulEmptyReduceIsHonored() {
        let result = SummaryConsolidation.finalSummaryBullets(
            intermediate: ["chatter", "more chatter"],
            anyChunkFailed: false,
            reduce: .success([]),
            maxBullets: 6
        )
        #expect(result.isEmpty)
    }

    @Test("A failed reduce ships the per-chunk bullets only when they fit")
    func failedReduceFallsBackWhenItFits() {
        let intermediate = ["one", "two", "three"]
        let result = SummaryConsolidation.finalSummaryBullets(
            intermediate: intermediate,
            anyChunkFailed: false,
            reduce: .failure(.timedOut),
            maxBullets: 6
        )
        #expect(result == intermediate)
    }

    @Test("A failed reduce omits rather than shipping the meeting's opening as its summary")
    func failedReduceOmitsRatherThanTruncate() {
        let intermediate = (1...20).map { "bullet \($0)" }
        let result = SummaryConsolidation.finalSummaryBullets(
            intermediate: intermediate,
            anyChunkFailed: false,
            reduce: .failure(.other),
            maxBullets: 6
        )
        // The old code returned the first six of these and called it the
        // meeting summary.
        #expect(result.isEmpty)
    }

    @Test("A failed summary chunk omits the section")
    func failedSummaryChunkOmits() {
        let result = SummaryConsolidation.finalSummaryBullets(
            intermediate: ["from the chunks that worked"],
            anyChunkFailed: true,
            reduce: .success(["a tidy but partial summary"]),
            maxBullets: 6
        )
        #expect(result.isEmpty)
    }

    @Test("No intermediate bullets means no summary")
    func noIntermediateMeansNoSummary() {
        let result = SummaryConsolidation.finalSummaryBullets(
            intermediate: [],
            anyChunkFailed: false,
            reduce: nil,
            maxBullets: 6
        )
        #expect(result.isEmpty)
    }

    @Test("A successful reduce is capped at the presentation limit")
    func successfulReduceIsCapped() {
        let result = SummaryConsolidation.finalSummaryBullets(
            intermediate: ["a", "b"],
            anyChunkFailed: false,
            reduce: .success((1...10).map { "reduced \($0)" }),
            maxBullets: 6
        )
        #expect(result.count == 6)
        #expect(result.first == "reduced 1")
    }

    // MARK: Failure classification

    @Test("Guardrail refusals are classified as refusals, so they recover as plain text")
    func guardrailViolationIsRefused() {
        let error = LanguageModelSession.GenerationError.guardrailViolation(.init(debugDescription: "test"))
        #expect(ModelRequestFailure(error) == .refused)
    }

    @Test("A timeout is classified as a timeout, not a generic failure")
    func timeoutIsClassified() {
        #expect(ModelRequestFailure(TimeoutError()) == .timedOut)
    }

    @Test("An unrecognized error classifies as other rather than crashing")
    func unknownErrorIsOther() {
        struct Mystery: Error {}
        #expect(ModelRequestFailure(Mystery()) == .other)
        #expect(ModelRequestFailure(CancellationError()) == .other)
    }

    @Test("map preserves failure instead of turning it into an empty success")
    func mapPreservesFailure() {
        let failed = ModelRequestOutcome<[String]>.failure(.contextWindowExceeded)
        let mapped = failed.map { $0.map { $0.uppercased() } }
        #expect(!mapped.succeeded)
        #expect(mapped.value == nil)

        let ok = ModelRequestOutcome<[String]>.success(["a"])
        #expect(ok.map { $0 + ["b"] }.value == ["a", "b"])
    }
}
