import Foundation

/// Metadata about one summarization run, written to `session.json` so real
/// meetings show how their summary was produced. Never carries meeting content.
struct SummaryDiagnostics: Sendable, Equatable, Codable {
    enum SectionStatus: String, Sendable, Codable {
        /// The caller didn't ask for this section.
        case disabled
        /// Every part of the meeting was processed.
        case complete
        /// A small share of the meeting could not be processed; the section
        /// shipped with a visible note.
        case partial
        /// Too much of the meeting could not be processed; the section was left out.
        case omitted
        /// Everything was processed and the model found nothing to report.
        case empty
    }

    var inputTokens: Int?
    var sections = 0
    var summaryStatus: SectionStatus = .disabled
    var actionItemsStatus: SectionStatus = .disabled
    var summaryReduceLevels = 0
    var actionConsolidationSteps = 0
    var requests = 0
    var refusals = 0
    var plainTextRecoveries = 0
    var timeouts = 0
    var splits = 0
    var otherFailures = 0
    var summaryUncoveredTokens = 0
    var actionItemsUncoveredTokens = 0
    var modelSeconds = 0.0
    var modelVariant: String?
    var contextSize: Int?
}

/// Summary + action item generation over an injected `SummaryLanguageModel`.
///
/// Shape of a run:
/// 1. Split the meeting into sections that each fit `requestInputTokens`.
/// 2. Map: summarize and extract action items per section, **one request at a
///    time** — the on-device model serves requests sequentially anyway, so
///    concurrent requests only queue, and a queued request spends its deadline
///    waiting.
/// 3. Recover per request: a refused structured request is retried as plain
///    text; a timeout, context overflow, or second refusal splits the span in
///    half; any other failure gets one retry.
/// 4. Reduce: section bullets are combined in levels until they fit one final
///    request; action candidates are consolidated in order, batch by batch.
/// 5. Coverage: a section ships complete, ships with a note when only a small
///    share of the meeting could not be processed, or is left out.
struct SummaryPipeline: Sendable {
    let model: any SummaryLanguageModel
    /// Input ceiling for every request, including reduce and consolidation.
    /// Injectable so `SummaryBenchTests` can measure other budgets against a
    /// real transcript; production uses the default.
    let requestInputTokens: Int

    init(model: any SummaryLanguageModel, requestInputTokens: Int = SummaryPipeline.defaultRequestInputTokens) {
        self.model = model
        self.requestInputTokens = requestInputTokens
    }

    /// Per-request overhead dominates, so *smaller chunks are slower and worse*.
    /// Measured with `SummaryBenchTests` on two real meetings (macOS 27.0, M3
    /// Pro, AFM 3 Core Advanced, idle machine). 70 minutes: 1,500 tokens = 49
    /// requests in 102s with a timeout and 11 refusals; 2,500 = 27 requests in
    /// 69s; 3,500 = 16 requests in 57s and no timeout even against the old 15s
    /// deadline; 5,000 and 6,500 bought nothing (63s, 65s). 55 minutes: 1,500 =
    /// 36 requests in 81s and an *empty* action-item list, which ships as
    /// "no action items"; 3,000 = 18 requests in 68s and three items found.
    /// Chunks this small starve the model of the context a commitment needs.
    /// Grounding (share of summary words present in the transcript) tracked the
    /// same way: 0.56-0.58 at 1,500 against 0.64-0.70 above it.
    ///
    /// Do not raise this toward `contextSize` (8,192 on 27): the gain is flat
    /// past ~3,500 and a longer input still costs latency. Only benchmark
    /// against real transcripts — repetitive synthetic text runs about twice as
    /// fast at the same size.
    static let defaultRequestInputTokens = 3000
    /// Real transcripts measured 1.70-1.83 tokens per word, speaker headers
    /// included. Used where the OS can't count tokens (before macOS 26.4).
    static let fallbackTokensPerWord = 1.85
    static let chunkSafetyFactor = 0.85
    static let minChunkWords = 120
    static let maxSplitDepth = 2
    static let minSplitTokens = 200
    static let maxReduceLevels = 4
    /// Consolidation runs in batches that each fit one request, so the number
    /// of candidates no longer needs a ceiling — dropping the tail of the list
    /// would drop exactly the commitments made at the end of the meeting. This
    /// bounds total finalization time on a pathological meeting instead.
    static let maxConsolidationSteps = 16
    /// A section may ship, with a note, when at most this share of the
    /// meeting's input could not be processed.
    static let partialCoverageLimit = 0.15
    static let maxSummaryBullets = 6
    static let maxActionItems = 12
    static let minBulletCharacters = 3

    struct Section: Sendable {
        let text: String
        let tokens: Int
    }

    func summarize(
        transcript: String,
        generateSummary: Bool,
        generateActionItems: Bool
    ) async -> SummaryResult {
        let body = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, generateSummary || generateActionItems else { return .empty }

        let clock = ContinuousClock()
        let start = clock.now
        var diagnostics = SummaryDiagnostics()
        let described = await model.modelDescription()
        diagnostics.modelVariant = described.variant
        diagnostics.contextSize = described.contextSize

        let measured = await model.tokenCount(body)
        diagnostics.inputTokens = measured
        let totalTokens = measured ?? Self.estimateTokens(body)
        let sections = await plan(body, tokens: totalTokens)
        diagnostics.sections = sections.count

        var summary: [String] = []
        var summaryIsPartial = false
        if generateSummary {
            (summary, summaryIsPartial) = await summarizeSections(sections, totalTokens: totalTokens, diagnostics: &diagnostics)
        }

        var actions: [ActionItem] = []
        var actionsArePartial = false
        if generateActionItems {
            (actions, actionsArePartial) = await extractActionItems(sections, totalTokens: totalTokens, diagnostics: &diagnostics)
        }

        let elapsed = start.duration(to: clock.now)
        diagnostics.modelSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return SummaryResult(
            summary: summary,
            actionItems: actions,
            summaryIsPartial: summaryIsPartial,
            actionItemsArePartial: actionsArePartial,
            diagnostics: diagnostics
        )
    }

    // MARK: Planning

    static func estimateTokens(_ text: String) -> Int {
        Int((Double(SummarizerTextProcessing.wordCount(text)) * fallbackTokensPerWord).rounded(.up))
    }

    private func count(_ text: String) async -> Int {
        await model.tokenCount(text) ?? Self.estimateTokens(text)
    }

    private func plan(_ body: String, tokens: Int) async -> [Section] {
        guard tokens > requestInputTokens else { return [Section(text: body, tokens: tokens)] }
        let words = max(1, SummarizerTextProcessing.wordCount(body))
        let maxWords = SummarizerTextProcessing.tokenDerivedChunkWords(
            bodyTokens: tokens,
            wordCount: words,
            inputTokenBudget: requestInputTokens,
            safetyFactor: Self.chunkSafetyFactor,
            minWords: Self.minChunkWords
        )
        var sections: [Section] = []
        for chunk in SummarizerTextProcessing.speakerTurnChunks(body, maxWords: maxWords) {
            sections += await fit(chunk, depth: 0)
        }
        return sections
    }

    /// Measure a chunk and halve it while it still runs over budget — dense
    /// stretches of speech beat the whole-meeting average the word cap assumed.
    private func fit(_ text: String, depth: Int) async -> [Section] {
        let tokens = await count(text)
        guard tokens > requestInputTokens, depth < 3,
              let (first, second) = SummarizerTextProcessing.halves(text) else {
            return [Section(text: text, tokens: tokens)]
        }
        let left = await fit(first, depth: depth + 1)
        let right = await fit(second, depth: depth + 1)
        return left + right
    }

    // MARK: Recovery

    /// Run one request with recovery; see the type's doc comment for the rules.
    /// Returns the payloads in transcript order and the input tokens that could
    /// not be processed. With `allowSplit` false (reduce and consolidation
    /// prompts, which aren't transcript text), an unrecoverable request returns
    /// no payload.
    private func withRecovery<T: Sendable>(
        _ section: Section,
        depth: Int = 0,
        allowSplit: Bool,
        diagnostics: inout SummaryDiagnostics,
        request: (_ text: String, _ depth: Int, _ plainText: Bool) async -> ModelRequestOutcome<T>
    ) async -> (payloads: [T], uncovered: Int) {
        guard !Task.isCancelled else { return ([], section.tokens) }

        diagnostics.requests += 1
        switch await request(section.text, depth, false) {
        case .success(let value):
            return ([value], 0)

        case .failure(.refused):
            diagnostics.refusals += 1
            diagnostics.requests += 1
            let plain = await request(section.text, depth, true)
            if case .success(let value) = plain {
                diagnostics.plainTextRecoveries += 1
                return ([value], 0)
            }
            if case .failure(.refused) = plain { diagnostics.refusals += 1 }
            // Splitting isolates the passage that trips the guardrail, so the
            // rest of the span still counts.
            return await split(section, depth: depth, allowSplit: allowSplit, diagnostics: &diagnostics, request: request)

        case .failure(.timedOut), .failure(.contextWindowExceeded):
            diagnostics.timeouts += 1
            return await split(section, depth: depth, allowSplit: allowSplit, diagnostics: &diagnostics, request: request)

        case .failure(.other):
            diagnostics.otherFailures += 1
            guard !Task.isCancelled else { return ([], section.tokens) }
            diagnostics.requests += 1
            if case .success(let value) = await request(section.text, depth, false) {
                return ([value], 0)
            }
            return ([], section.tokens)
        }
    }

    private func split<T: Sendable>(
        _ section: Section,
        depth: Int,
        allowSplit: Bool,
        diagnostics: inout SummaryDiagnostics,
        request: (_ text: String, _ depth: Int, _ plainText: Bool) async -> ModelRequestOutcome<T>
    ) async -> (payloads: [T], uncovered: Int) {
        guard allowSplit, depth < Self.maxSplitDepth, section.tokens >= Self.minSplitTokens,
              let (first, second) = SummarizerTextProcessing.halves(section.text) else {
            return ([], section.tokens)
        }
        diagnostics.splits += 1
        let firstTokens = await count(first)
        let left = await withRecovery(
            Section(text: first, tokens: firstTokens), depth: depth + 1, allowSplit: true,
            diagnostics: &diagnostics, request: request
        )
        let right = await withRecovery(
            Section(text: second, tokens: max(0, section.tokens - firstTokens)), depth: depth + 1, allowSplit: true,
            diagnostics: &diagnostics, request: request
        )
        return (left.payloads + right.payloads, left.uncovered + right.uncovered)
    }

    /// Complete, partial, omitted, or empty — the rule every section follows.
    static func coverageStatus(uncovered: Int, total: Int, hasContent: Bool) -> SummaryDiagnostics.SectionStatus {
        guard uncovered > 0 else { return hasContent ? .complete : .empty }
        guard hasContent, total > 0, Double(uncovered) / Double(total) <= partialCoverageLimit else { return .omitted }
        return .partial
    }

    // MARK: Summary

    private func summarizeSections(
        _ sections: [Section],
        totalTokens: Int,
        diagnostics: inout SummaryDiagnostics
    ) async -> (bullets: [String], partial: Bool) {
        if sections.count == 1 {
            // The whole meeting fits one request: ask for the meeting-shaped
            // summary directly. Halves from a recovery split are sections.
            let result = await withRecovery(sections[0], allowSplit: true, diagnostics: &diagnostics) { text, depth, plain in
                await model.bullets(text, request: depth == 0 ? .meeting : .section, plainText: plain)
            }
            if result.uncovered == 0, result.payloads.count == 1 {
                let bullets = Self.clean(result.payloads[0], cap: Self.maxSummaryBullets)
                diagnostics.summaryStatus = bullets.isEmpty ? .empty : .complete
                return (bullets, false)
            }
            return await reduceSummary(result.payloads.flatMap { $0 }, uncovered: result.uncovered, totalTokens: totalTokens, diagnostics: &diagnostics)
        }

        var notes: [String] = []
        var uncovered = 0
        for section in sections {
            let result = await withRecovery(section, allowSplit: true, diagnostics: &diagnostics) { text, _, plain in
                await model.bullets(text, request: .section, plainText: plain)
            }
            notes += result.payloads.flatMap { $0 }
            uncovered += result.uncovered
        }
        return await reduceSummary(notes, uncovered: uncovered, totalTokens: totalTokens, diagnostics: &diagnostics)
    }

    private func reduceSummary(
        _ notes: [String],
        uncovered: Int,
        totalTokens: Int,
        diagnostics: inout SummaryDiagnostics
    ) async -> (bullets: [String], partial: Bool) {
        var items = Self.clean(notes, cap: nil)
        diagnostics.summaryUncoveredTokens = uncovered
        let status = Self.coverageStatus(uncovered: uncovered, total: totalTokens, hasContent: !items.isEmpty)
        guard status == .complete || status == .partial else {
            if status == .omitted {
                NSLog("[SerialNotes/Summary] summary omitted: %d of %d input tokens could not be processed", uncovered, totalTokens)
            }
            diagnostics.summaryStatus = status
            return ([], false)
        }
        let partial = status == .partial

        // Combine notes in levels until they fit one final request. Each level
        // must shrink the list, so this always terminates.
        var level = 0
        while level < Self.maxReduceLevels, !Task.isCancelled {
            let joined = Self.bulletList(items)
            let tokens = await count(Self.finalReducePrompt(items))
            guard tokens > requestInputTokens else { break }
            var next: [String] = []
            var failed = false
            for group in Self.groups(items, joinedTokens: tokens, joinedCharacters: joined.count, budgetTokens: requestInputTokens) {
                let prompt = Self.sectionReducePrompt(group)
                let result = await withRecovery(Section(text: prompt, tokens: 0), allowSplit: false, diagnostics: &diagnostics) { text, _, plain in
                    await model.bullets(text, request: .section, plainText: plain)
                }
                guard let reduced = result.payloads.first else { failed = true; break }
                next += Self.clean(reduced, cap: nil)
            }
            level += 1
            diagnostics.summaryReduceLevels = level
            guard !failed, !next.isEmpty, next.count < items.count else { break }
            items = next
        }

        // Never send a request known to exceed the budget: when the levels above
        // couldn't shrink the notes enough, fall back without asking.
        let finalPrompt = Self.finalReducePrompt(items)
        let reduce: ModelRequestOutcome<[String]>
        if items.count <= 1 {
            reduce = .success(items)
        } else if await count(finalPrompt) > requestInputTokens {
            reduce = .failure(.contextWindowExceeded)
        } else {
            let final = await withRecovery(Section(text: finalPrompt, tokens: 0), allowSplit: false, diagnostics: &diagnostics) { text, _, plain in
                await model.bullets(text, request: .meeting, plainText: plain)
            }
            reduce = final.payloads.first.map { .success(Self.clean($0, cap: nil)) } ?? .failure(.other)
        }
        let bullets = SummaryConsolidation.finalSummaryBullets(
            intermediate: items,
            anyChunkFailed: false,
            reduce: reduce,
            maxBullets: Self.maxSummaryBullets
        )
        if bullets.isEmpty {
            diagnostics.summaryStatus = reduce.succeeded ? .empty : .omitted
            return ([], false)
        }
        diagnostics.summaryStatus = status
        return (bullets, partial)
    }

    // MARK: Action items

    private func extractActionItems(
        _ sections: [Section],
        totalTokens: Int,
        diagnostics: inout SummaryDiagnostics
    ) async -> (items: [ActionItem], partial: Bool) {
        var collected: [ActionItem] = []
        var uncovered = 0
        var payloadCount = 0
        for section in sections {
            let result = await withRecovery(section, allowSplit: true, diagnostics: &diagnostics) { text, _, plain in
                await model.actionItems(text, plainText: plain)
            }
            payloadCount += result.payloads.count
            collected += result.payloads.flatMap { $0 }
            uncovered += result.uncovered
        }
        diagnostics.actionItemsUncoveredTokens = uncovered

        // Deduplicate but do NOT apply the user-facing cap yet: capping before
        // consolidation lets an early section's exploratory suggestions crowd
        // out the commitments made at the end of the meeting.
        let candidates = ActionItemPostProcessing.sanitize(collected, maxItems: Int.max, minCharacters: Self.minBulletCharacters)
        let status = Self.coverageStatus(uncovered: uncovered, total: totalTokens, hasContent: !candidates.isEmpty)
        guard status == .complete || status == .partial else {
            if status == .omitted {
                NSLog("[SerialNotes/Summary] action items omitted: %d of %d input tokens could not be processed", uncovered, totalTokens)
            }
            diagnostics.actionItemsStatus = status
            return ([], false)
        }
        let partial = status == .partial

        // One request over the whole meeting already applied the consolidation
        // instructions; there is nothing to merge across sections.
        guard payloadCount > 1, candidates.count > 1 else {
            let items = SummaryConsolidation.finalActionItems(
                candidates: candidates, anyChunkFailed: false, consolidation: nil, maxItems: Self.maxActionItems
            )
            diagnostics.actionItemsStatus = items.isEmpty ? .empty : status
            return (items, partial && !items.isEmpty)
        }

        // Consolidate in transcript order, carrying the running list forward so
        // a later cancellation or revision can still override an earlier item.
        var consolidated: [ActionItem] = []
        var remaining = candidates[...]
        var failed = false
        while !remaining.isEmpty, !failed {
            guard !Task.isCancelled, diagnostics.actionConsolidationSteps < Self.maxConsolidationSteps else {
                if !Task.isCancelled {
                    NSLog("[SerialNotes/Summary] action consolidation stopped after %d steps with %d candidates left",
                          diagnostics.actionConsolidationSteps, remaining.count)
                }
                failed = true
                break
            }
            var batchSize = remaining.count
            while batchSize > 1 {
                let tokens = await count(Self.consolidationPrompt(consolidated + remaining.prefix(batchSize)))
                if tokens <= requestInputTokens { break }
                batchSize = max(1, batchSize / 2)
            }
            let prompt = Self.consolidationPrompt(consolidated + remaining.prefix(batchSize))
            let result = await withRecovery(Section(text: prompt, tokens: 0), allowSplit: false, diagnostics: &diagnostics) { text, _, plain in
                await model.actionItems(text, plainText: plain)
            }
            diagnostics.actionConsolidationSteps += 1
            guard let step = result.payloads.first else { failed = true; break }
            consolidated = ActionItemPostProcessing.sanitize(step, maxItems: Int.max, minCharacters: Self.minBulletCharacters)
            remaining = remaining.dropFirst(batchSize)
        }

        let items = SummaryConsolidation.finalActionItems(
            candidates: candidates,
            anyChunkFailed: false,
            consolidation: failed ? .failure(.other) : .success(consolidated),
            maxItems: Self.maxActionItems
        )
        if items.isEmpty {
            diagnostics.actionItemsStatus = failed ? .omitted : .empty
            return ([], false)
        }
        diagnostics.actionItemsStatus = status
        return (items, partial)
    }

    // MARK: Prompts and helpers

    static func clean(_ bullets: [String], cap: Int?) -> [String] {
        let cleaned = bullets
            .map { ActionItemPostProcessing.stripBulletPrefix($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= minBulletCharacters }
        guard let cap else { return cleaned }
        return Array(cleaned.prefix(cap))
    }

    static func bulletList(_ items: [String]) -> String {
        items.map { "- \($0)" }.joined(separator: "\n")
    }

    /// Consecutive groups of notes whose estimated size fits one request.
    static func groups(_ items: [String], joinedTokens: Int, joinedCharacters: Int, budgetTokens: Int) -> [[String]] {
        let tokensPerCharacter = Double(joinedTokens) / Double(max(joinedCharacters, 1))
        let budget = Double(budgetTokens) * 0.85
        var groups: [[String]] = []
        var current: [String] = []
        var currentTokens = 0.0
        for item in items {
            let itemTokens = Double(item.count + 3) * tokensPerCharacter
            if !current.isEmpty, currentTokens + itemTokens > budget {
                groups.append(current)
                current = []
                currentTokens = 0
            }
            current.append(item)
            currentTokens += itemTokens
        }
        if !current.isEmpty { groups.append(current) }
        return groups
    }

    static func sectionReducePrompt(_ items: [String]) -> String {
        """
        These are notes from consecutive sections of one meeting, in order. \
        Combine them into up to 3 bullets capturing the main topics, decisions, \
        and outcomes. Remove redundancy. Keep each bullet to one sentence.

        \(bulletList(items))
        """
    }

    static func finalReducePrompt(_ items: [String]) -> String {
        """
        These are notes from consecutive sections of one meeting, in order. \
        Combine them into one final summary of 3 to 6 bullets capturing the \
        meeting's main topics, decisions, and outcomes. Remove redundancy. Keep \
        each bullet to one sentence.

        \(bulletList(items))
        """
    }

    static func consolidationPrompt(_ items: [ActionItem]) -> String {
        let joined = items.enumerated().map { index, item in
            let owner = item.owner.map { "[\($0)] " } ?? ""
            return "\(index + 1). \(owner)\(item.task)"
        }.joined(separator: "\n")
        return """
            Consolidate these candidate action items, listed in the order they came \
            up, into the final meeting action item list. Merge duplicates and \
            near-duplicates. Prefer the final commitment over earlier exploratory \
            wording, and drop anything later cancelled. Remove in-meeting \
            facilitation steps or tasks already completed during the call. If \
            several people share one assignment, keep it as one group-owned item. \
            Keep deadlines. Return only final future work.

            \(joined)
            """
    }
}
