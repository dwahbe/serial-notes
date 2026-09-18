import Foundation
import Testing

@testable import SerialNotes

/// These tests pin how the pipeline chunks, splits, reduces, and consolidates.
/// They fix the budget so tuning `SummaryPipeline.defaultRequestInputTokens`
/// against real meetings can't silently change what they cover.
private let testRequestTokens = 1500

/// Scripted stand-in for the on-device model: two tokens per word, and
/// per-request behavior chosen by rules over the request text. Records every
/// call and the peak number of concurrent requests.
private final class ScriptedSummaryModel: SummaryLanguageModel, @unchecked Sendable {
    struct Call: Sendable {
        enum Kind: Sendable, Equatable { case bullets(SummaryBulletRequest), actionItems }
        let kind: Kind
        let plainText: Bool
        let tokens: Int
        let text: String
    }

    typealias BulletRule = @Sendable (_ text: String, _ request: SummaryBulletRequest, _ plainText: Bool) -> ModelRequestOutcome<[String]>?
    typealias ActionRule = @Sendable (_ text: String, _ plainText: Bool) -> ModelRequestOutcome<[ActionItem]>?

    private let lock = NSLock()
    private var recorded: [Call] = []
    private var inFlight = 0
    private var peak = 0
    private let bulletRule: BulletRule
    private let actionRule: ActionRule

    init(bullets: @escaping BulletRule = { _, _, _ in nil }, actions: @escaping ActionRule = { _, _ in nil }) {
        bulletRule = bullets
        actionRule = actions
    }

    var calls: [Call] { lock.withLock { recorded } }
    var peakConcurrency: Int { lock.withLock { peak } }

    static func tokens(_ text: String) -> Int { SummarizerTextProcessing.wordCount(text) * 2 }

    func tokenCount(_ text: String) async -> Int? { Self.tokens(text) }

    private func enter(_ call: Call) {
        lock.withLock {
            recorded.append(call)
            inFlight += 1
            peak = max(peak, inFlight)
        }
    }

    private func leave() { lock.withLock { inFlight -= 1 } }

    func bullets(_ prompt: String, request: SummaryBulletRequest, plainText: Bool) async -> ModelRequestOutcome<[String]> {
        enter(Call(kind: .bullets(request), plainText: plainText, tokens: Self.tokens(prompt), text: prompt))
        await Task.yield()
        defer { leave() }
        if let scripted = bulletRule(prompt, request, plainText) { return scripted }
        return .success(["Notes about \(Self.markers(in: prompt).joined(separator: " "))"])
    }

    func actionItems(_ prompt: String, plainText: Bool) async -> ModelRequestOutcome<[ActionItem]> {
        enter(Call(kind: .actionItems, plainText: plainText, tokens: Self.tokens(prompt), text: prompt))
        await Task.yield()
        defer { leave() }
        if let scripted = actionRule(prompt, plainText) { return scripted }
        return .success([])
    }

    func prewarm() async {}
    func modelDescription() async -> (variant: String?, contextSize: Int?) { ("Scripted", 8192) }

    /// Section markers ("S12") present in a request, in order.
    static func markers(in text: String) -> [String] {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.hasPrefix("S") && Int($0.dropFirst()) != nil }
    }
}

/// A meeting of `turns` speaker turns, each `wordsPerTurn` words long and
/// tagged with a marker ("S0", "S1", ...) so tests can see what a request held.
private func meeting(turns: Int, wordsPerTurn: Int = 40, extra: [Int: String] = [:]) -> String {
    (0..<turns).map { i in
        let speaker = i.isMultiple(of: 2) ? "Dylan" : "Person 1"
        let filler = Array(repeating: "talk", count: max(0, wordsPerTurn - 2)).joined(separator: " ")
        let tail = extra[i].map { " \($0)" } ?? ""
        return "**\(speaker)** (00:\(String(format: "%02d", i / 60)):\(String(format: "%02d", i % 60))): S\(i) \(filler)\(tail)"
    }.joined(separator: "\n\n")
}

@Suite("Summary pipeline")
struct SummaryPipelineTests {

    // MARK: Planning and budget

    @Test("A meeting that fits one request gets one meeting-shaped summary request")
    func shortMeetingIsSinglePass() async {
        let model = ScriptedSummaryModel()
        let result = await SummaryPipeline(model: model, requestInputTokens: testRequestTokens).summarize(
            transcript: meeting(turns: 10), generateSummary: true, generateActionItems: true
        )
        let bulletCalls = model.calls.filter { if case .bullets = $0.kind { return true }; return false }
        #expect(bulletCalls.count == 1)
        #expect(bulletCalls.first?.kind == .bullets(.meeting))
        #expect(result.diagnostics?.sections == 1)
        #expect(result.diagnostics?.summaryStatus == .complete)
        #expect(!result.summaryIsPartial)
    }

    @Test("No request of any kind exceeds the input budget, and requests never overlap")
    func longMeetingStaysWithinBudgetSequentially() async {
        let model = ScriptedSummaryModel(
            actions: { text, _ in
                // Every section yields two long candidates, forcing consolidation batches.
                let marks = ScriptedSummaryModel.markers(in: text)
                guard !text.hasPrefix("Consolidate") else { return nil }
                return .success(marks.prefix(2).map {
                    ActionItem(task: "Follow up on \($0) " + Array(repeating: "detail", count: 25).joined(separator: " "), owner: nil)
                })
            }
        )
        let result = await SummaryPipeline(model: model, requestInputTokens: testRequestTokens).summarize(
            transcript: meeting(turns: 300), generateSummary: true, generateActionItems: true
        )
        #expect(model.calls.count > 10)
        #expect(model.calls.allSatisfy { $0.tokens <= testRequestTokens },
                "largest request: \(model.calls.map(\.tokens).max() ?? 0) tokens")
        #expect(model.peakConcurrency == 1)
        #expect((result.diagnostics?.sections ?? 0) > 1)
    }

    // MARK: Refusals

    @Test("A refused structured request is recovered as plain text")
    func refusalRecoversAsPlainText() async {
        let model = ScriptedSummaryModel(bullets: { text, _, plainText in
            text.contains("S40") && !plainText && !text.hasPrefix("These are notes") ? .failure(.refused) : nil
        })
        let result = await SummaryPipeline(model: model, requestInputTokens: testRequestTokens).summarize(
            transcript: meeting(turns: 120), generateSummary: true, generateActionItems: false
        )
        #expect(result.diagnostics?.refusals == 1)
        #expect(result.diagnostics?.plainTextRecoveries == 1)
        #expect(result.diagnostics?.summaryStatus == .complete)
        #expect(!result.summary.isEmpty)
        #expect(!result.summaryIsPartial)
    }

    @Test("A passage refused in every mode is isolated by splitting, and the section ships with a note")
    func doubleRefusalIsolatesThePassage() async {
        let model = ScriptedSummaryModel(bullets: { text, _, _ in
            text.contains("POISON") && !text.hasPrefix("These are notes") ? .failure(.refused) : nil
        })
        let result = await SummaryPipeline(model: model, requestInputTokens: testRequestTokens).summarize(
            transcript: meeting(turns: 200, extra: [57: "POISON"]),
            generateSummary: true,
            generateActionItems: false
        )
        let diagnostics = result.diagnostics
        #expect((diagnostics?.splits ?? 0) >= 1)
        #expect((diagnostics?.summaryUncoveredTokens ?? 0) > 0)
        #expect(diagnostics?.summaryStatus == .partial)
        #expect(result.summaryIsPartial)
        #expect(!result.summary.isEmpty)
    }

    @Test("When too much of the meeting can't be processed, the section is omitted")
    func widespreadFailureOmitsTheSection() async {
        let model = ScriptedSummaryModel(
            bullets: { _, _, _ in .failure(.refused) },
            actions: { _, _ in .failure(.refused) }
        )
        let result = await SummaryPipeline(model: model, requestInputTokens: testRequestTokens).summarize(
            transcript: meeting(turns: 120), generateSummary: true, generateActionItems: true
        )
        #expect(result.summary.isEmpty)
        #expect(result.actionItems.isEmpty)
        #expect(result.diagnostics?.summaryStatus == .omitted)
        #expect(result.diagnostics?.actionItemsStatus == .omitted)
    }

    // MARK: Timeouts

    @Test("A timed-out section is split and both halves still count")
    func timeoutSplitsAndRecovers() async {
        let model = ScriptedSummaryModel(bullets: { text, _, _ in
            // Anything over 900 tokens "times out".
            ScriptedSummaryModel.tokens(text) > 900 && !text.hasPrefix("These are notes") ? .failure(.timedOut) : nil
        })
        let result = await SummaryPipeline(model: model, requestInputTokens: testRequestTokens).summarize(
            transcript: meeting(turns: 120), generateSummary: true, generateActionItems: false
        )
        #expect((result.diagnostics?.timeouts ?? 0) >= 1)
        #expect((result.diagnostics?.splits ?? 0) >= 1)
        #expect(result.diagnostics?.summaryStatus == .complete)
    }

    @Test("Other failures get exactly one retry")
    func otherFailureRetriesOnce() async {
        let attempts = CallCounter()
        let model = ScriptedSummaryModel(bullets: { _, _, _ in
            attempts.increment() == 1 ? .failure(.other) : nil
        })
        let result = await SummaryPipeline(model: model, requestInputTokens: testRequestTokens).summarize(
            transcript: meeting(turns: 10), generateSummary: true, generateActionItems: false
        )
        #expect(result.diagnostics?.otherFailures == 1)
        #expect(result.diagnostics?.summaryStatus == .complete)
        #expect(model.calls.count == 2)
    }

    // MARK: Reduce

    @Test("Section notes are combined in levels until the final request fits")
    func reduceLevelsShrinkUntilFinalFits() async {
        let longBullet = Array(repeating: "point", count: 60).joined(separator: " ")
        let model = ScriptedSummaryModel(bullets: { text, request, _ in
            if text.hasPrefix("These are notes") {
                return request == .meeting ? .success(["Final one", "Final two", "Final three"]) : .success(["Combined \(longBullet)"])
            }
            return .success([longBullet + " a", longBullet + " b", longBullet + " c"])
        })
        let result = await SummaryPipeline(model: model, requestInputTokens: testRequestTokens).summarize(
            transcript: meeting(turns: 300), generateSummary: true, generateActionItems: false
        )
        #expect((result.diagnostics?.summaryReduceLevels ?? 0) >= 1)
        #expect(result.summary == ["Final one", "Final two", "Final three"])
        #expect(model.calls.allSatisfy { $0.tokens <= testRequestTokens })
    }

    @Test("A reduce that never shrinks the notes still terminates")
    func nonShrinkingReduceTerminates() async {
        let longBullet = Array(repeating: "point", count: 60).joined(separator: " ")
        let model = ScriptedSummaryModel(bullets: { text, request, _ in
            if text.hasPrefix("These are notes"), request == .section {
                return .success((0..<50).map { "Worse \($0) \(longBullet)" })
            }
            return .success([longBullet + " a", longBullet + " b", longBullet + " c"])
        })
        let result = await SummaryPipeline(model: model, requestInputTokens: testRequestTokens).summarize(
            transcript: meeting(turns: 300), generateSummary: true, generateActionItems: false
        )
        #expect((result.diagnostics?.summaryReduceLevels ?? 0) <= SummaryPipeline.maxReduceLevels)
        #expect(result.summary.count <= SummaryPipeline.maxSummaryBullets)
    }

    // MARK: Action items

    @Test("A consolidation that returns nothing is authoritative")
    func emptyConsolidationIsAuthoritative() async {
        let model = ScriptedSummaryModel(actions: { text, _ in
            if text.hasPrefix("Consolidate") { return .success([]) }
            return .success(ScriptedSummaryModel.markers(in: text).prefix(1).map { ActionItem(task: "Maybe \($0)", owner: nil) })
        })
        let result = await SummaryPipeline(model: model, requestInputTokens: testRequestTokens).summarize(
            transcript: meeting(turns: 120), generateSummary: false, generateActionItems: true
        )
        #expect(result.actionItems.isEmpty)
        #expect(result.diagnostics?.actionItemsStatus == .empty)
    }

    @Test("Commitments from the end of a long meeting survive batched consolidation")
    func lateCommitmentsSurviveBatchedConsolidation() async {
        let padding = Array(repeating: "context", count: 30).joined(separator: " ")
        let model = ScriptedSummaryModel(actions: { text, _ in
            if text.hasPrefix("Consolidate") {
                // Keep only final commitments, in order.
                let kept = text.split(separator: "\n")
                    .filter { $0.contains("COMMIT") }
                    .map { line -> ActionItem in
                        let task = line.drop(while: { $0 != " " }).trimmingCharacters(in: .whitespaces)
                        return ActionItem(task: task, owner: nil)
                    }
                return .success(kept)
            }
            let marks = ScriptedSummaryModel.markers(in: text)
            var items = marks.prefix(3).map { ActionItem(task: "Explore \($0) \(padding)", owner: nil) }
            if text.contains("S290") { items.append(ActionItem(task: "COMMIT ship the migration", owner: nil)) }
            if text.contains("S295") { items.append(ActionItem(task: "COMMIT book the retro", owner: nil)) }
            return .success(items)
        })
        let result = await SummaryPipeline(model: model, requestInputTokens: testRequestTokens).summarize(
            transcript: meeting(turns: 300), generateSummary: false, generateActionItems: true
        )
        #expect((result.diagnostics?.actionConsolidationSteps ?? 0) > 1)
        #expect(result.actionItems.map(\.task).contains("COMMIT ship the migration"))
        #expect(result.actionItems.map(\.task).contains("COMMIT book the retro"))
        #expect(model.calls.allSatisfy { $0.tokens <= testRequestTokens })
    }

    // MARK: Coverage rule

    @Test("Coverage status follows the partial limit exactly")
    func coverageStatusRule() {
        #expect(SummaryPipeline.coverageStatus(uncovered: 0, total: 1000, hasContent: true) == .complete)
        #expect(SummaryPipeline.coverageStatus(uncovered: 0, total: 1000, hasContent: false) == .empty)
        #expect(SummaryPipeline.coverageStatus(uncovered: 150, total: 1000, hasContent: true) == .partial)
        #expect(SummaryPipeline.coverageStatus(uncovered: 151, total: 1000, hasContent: true) == .omitted)
        // Never claim "nothing to report" about a meeting that wasn't fully read.
        #expect(SummaryPipeline.coverageStatus(uncovered: 10, total: 1000, hasContent: false) == .omitted)
    }

    @Test("Partial sections render a visible note")
    func partialSectionsRenderANote() {
        let result = SummaryResult(
            summary: ["One"],
            actionItems: [ActionItem(task: "Two", owner: nil)],
            summaryIsPartial: true,
            actionItemsArePartial: true
        )
        let rendered = TranscriptFormatter.summarySections(result)
        #expect(rendered.contains(TranscriptFormatter.partialSummaryNote))
        #expect(rendered.contains(TranscriptFormatter.partialActionItemsNote))
        let complete = TranscriptFormatter.summarySections(SummaryResult(summary: ["One"], actionItems: []))
        #expect(!complete.contains(TranscriptFormatter.partialSummaryNote))
    }

    // MARK: Cancellation

    @Test("Cancelling a run stops further model requests")
    func cancellationStopsRequests() async {
        let gate = CallCounter()
        let model = ScriptedSummaryModel(bullets: { _, _, _ in
            _ = gate.increment()
            return nil
        })
        let task = Task {
            await SummaryPipeline(model: model, requestInputTokens: testRequestTokens).summarize(
                transcript: meeting(turns: 300), generateSummary: true, generateActionItems: true
            )
        }
        task.cancel()
        _ = await task.value
        // A cancelled run may finish at most the request already in flight.
        #expect(model.calls.count <= 1)
    }
}

/// Plain-text replies, pinned against the formats the model actually produces.
@Suite("Plain-text model output")
struct PlainTextModelOutputTests {

    @Test("Bullets tolerate doubled markers, numbering, and a preamble")
    func bulletsTolerateModelFormatting() {
        let reply = """
            Here is the summary:
            - - Budget moved to Q3.
            • Hiring paused.
            2. Launch date confirmed.
            """
        #expect(PlainTextModelOutput.bullets(reply) == .items(["Budget moved to Q3.", "Hiring paused.", "Launch date confirmed."]))
    }

    @Test("A prose refusal is recognized, and prose without bullets is unusable")
    func refusalAndUnusable() {
        #expect(PlainTextModelOutput.bullets("I'm sorry, but I can't help with that.") == .refusal)
        #expect(PlainTextModelOutput.bullets("The meeting covered several topics.") == .unusable)
    }

    @Test("Action items parse owners, plain tasks, and an intentional NONE")
    func actionItemsParse() {
        let reply = """
            - [Sarah] Ship the migration by Friday
            - Book the retro
            - [ ] Update the doc
            """
        #expect(PlainTextModelOutput.actionItems(reply) == .items([
            ActionItem(task: "Ship the migration by Friday", owner: "Sarah"),
            ActionItem(task: "Book the retro", owner: nil),
            ActionItem(task: "Update the doc", owner: nil),
        ]))
        #expect(PlainTextModelOutput.actionItems("NONE") == .items([]))
        #expect(PlainTextModelOutput.actionItems("- NONE") == .items([]))
        #expect(PlainTextModelOutput.actionItems("None.") == .items([]))
    }
}

/// Thread-safe counter for rules that need to count calls.
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() -> Int { lock.withLock { value += 1; return value } }
}
