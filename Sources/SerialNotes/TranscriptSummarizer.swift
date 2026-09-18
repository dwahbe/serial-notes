import Foundation
@preconcurrency import FoundationModels

/// One action item extracted from a transcript. `owner` is non-nil only when
/// the transcript explicitly names a responsible person or group — never inferred.
struct ActionItem: Sendable, Equatable {
    let task: String
    let owner: String?
}

struct SummaryResult: Sendable, Equatable {
    let summary: [String]
    let actionItems: [ActionItem]
    /// Part of the meeting could not be processed and the section reflects the
    /// rest. Rendered as a visible note so a partial section never passes as a
    /// whole-meeting result.
    var summaryIsPartial = false
    var actionItemsArePartial = false
    /// Metadata about how the result was produced, for `session.json`. Never
    /// carries meeting content.
    var diagnostics: SummaryDiagnostics? = nil

    static let empty = SummaryResult(summary: [], actionItems: [])

    var isEmpty: Bool { summary.isEmpty && actionItems.isEmpty }
}

protocol TranscriptSummarizer: Sendable {
    /// Returns a best-effort summary. Sections the caller didn't request are
    /// returned empty. On any internal failure, the corresponding section is
    /// empty — never throws.
    func summarize(
        transcript: String,
        generateSummary: Bool,
        generateActionItems: Bool
    ) async -> SummaryResult

    /// Optional warm-up — gives the underlying model a chance to load so the
    /// real call at session end doesn't pay cold-start latency. Default no-op
    /// for implementations that don't need it.
    func prewarm() async
}

extension TranscriptSummarizer {
    func prewarm() async {}
}

enum TranscriptSummarizerFactory {
    /// Returns `nil` when Foundation Models is unavailable on this device.
    /// Callers should skip the summary step entirely rather than fall back —
    /// a fabricated summary is worse than none.
    static func make() -> (any TranscriptSummarizer)? {
        switch SystemLanguageModel.default.availability {
        case .available:
            return FoundationModelsSummarizer()
        case .unavailable:
            return nil
        }
    }
}

// MARK: - Generable schemas

@Generable
struct MeetingSummary {
    @Guide(description: "3 to 6 short bullet points capturing the main topics, decisions, and outcomes. Each bullet is one sentence. Plain text — do not start bullets with '-' or '*'.", .maximumCount(6))
    let bullets: [String]
}

/// Map-stage schema. A section gets at most three bullets: output length, not
/// input length, dominates on-device latency, and every map bullet also costs
/// input tokens in the reduce step. An empty list is allowed so a section with
/// nothing summary-worthy doesn't invite a fabricated bullet.
@Generable
struct SectionSummary {
    @Guide(description: "Up to 3 short bullet points capturing this section's main topics, decisions, and outcomes. Each bullet is one sentence. Plain text — do not start bullets with '-' or '*'.", .maximumCount(3))
    let bullets: [String]
}

@Generable
struct GeneratedActionItem {
    @Guide(description: "What needs to be done, in one short sentence.")
    let task: String
    @Guide(description: "The responsible person or group if explicitly named, such as 'Dylan', 'Everyone', or 'John, Lily, and Bella'. Empty string if no owner was named — never infer.")
    let owner: String
}

@Generable
struct GeneratedActionItemList {
    @Guide(description: "Final consolidated future-work action items. Empty list when nothing was committed to.")
    let items: [GeneratedActionItem]
}

// MARK: - Foundation Models implementation

/// Production summarizer: the `SummaryPipeline` driven by the on-device model.
actor FoundationModelsSummarizer: TranscriptSummarizer {
    private let pipeline = SummaryPipeline(model: FoundationModelsSummaryModel())

    func prewarm() async {
        await pipeline.model.prewarm()
    }

    func summarize(
        transcript: String,
        generateSummary: Bool,
        generateActionItems: Bool
    ) async -> SummaryResult {
        await pipeline.summarize(
            transcript: transcript,
            generateSummary: generateSummary,
            generateActionItems: generateActionItems
        )
    }
}

enum ActionItemPostProcessing {
    static func sanitize(
        _ items: [GeneratedActionItem],
        maxItems: Int,
        minCharacters: Int
    ) -> [ActionItem] {
        sanitize(items.map { ActionItem(task: $0.task, owner: $0.owner) }, maxItems: maxItems, minCharacters: minCharacters)
    }

    static func sanitize(
        _ items: [ActionItem],
        maxItems: Int,
        minCharacters: Int
    ) -> [ActionItem] {
        var seen = Set<String>()
        var out: [ActionItem] = []
        for item in items {
            guard out.count < maxItems else { break }
            let task = stripBulletPrefix(item.task).trimmingCharacters(in: .whitespacesAndNewlines)
            guard task.count >= minCharacters else { continue }
            let trimmedOwner = (item.owner ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let owner: String? = trimmedOwner.isEmpty ? nil : trimmedOwner
            let key = normalize("\(owner ?? "") \(task)")
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            out.append(ActionItem(task: task, owner: owner))
        }
        return out
    }

    static func stripBulletPrefix(_ s: String) -> String {
        var trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = trimmed.first, first == "-" || first == "*" || first == "•" {
            trimmed.removeFirst()
            trimmed = trimmed.trimmingCharacters(in: .whitespaces)
        }
        return trimmed
    }

    static func normalize(_ s: String) -> String {
        s.lowercased().unicodeScalars.filter { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == " "
        }.map(String.init).joined()
    }
}

// MARK: - Shared text processing

enum SummarizerTextProcessing {
    /// Below this many words (headers included) the transcript is background
    /// noise or a stray recording, not a meeting — the model fabricates a
    /// generic one rather than summarizing. Callers skip the summary pass
    /// entirely: a fabricated summary is worse than none.
    static let minSummaryInputWords = 50

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }

    /// Convert a per-call input token budget into a word cap for
    /// `speakerTurnChunks`, scaled by the transcript's measured
    /// words-per-token density. `safetyFactor` absorbs chunks whose density
    /// runs hotter than the whole-transcript average.
    static func tokenDerivedChunkWords(
        bodyTokens: Int,
        wordCount: Int,
        inputTokenBudget: Int,
        safetyFactor: Double,
        minWords: Int
    ) -> Int {
        guard bodyTokens > 0, wordCount > 0, inputTokenBudget > 0 else { return minWords }
        let wordsPerToken = Double(wordCount) / Double(bodyTokens)
        let words = Int(Double(inputTokenBudget) * wordsPerToken * safetyFactor)
        return max(words, minWords)
    }

    /// Split a markdown transcript on speaker-turn boundaries (`**Speaker** (...):`),
    /// packing turns into chunks up to `maxWords`. Falls back to a single chunk
    /// when no turn markers are found.
    static func speakerTurnChunks(_ text: String, maxWords: Int) -> [String] {
        let turns = splitOnSpeakerTurns(text)
        guard !turns.isEmpty else { return [text] }

        var chunks: [String] = []
        var current: [String] = []
        var currentWords = 0

        for turn in turns {
            let turnWords = wordCount(turn)
            if !current.isEmpty && currentWords + turnWords > maxWords {
                chunks.append(current.joined(separator: "\n\n"))
                current.removeAll(keepingCapacity: true)
                currentWords = 0
            }
            if turnWords > maxWords {
                // A single turn can exceed the whole budget (a long merged
                // monologue). Packed as-is it would overflow the model's
                // context window and the request's content would silently
                // vanish from the summary — split it on word boundaries
                // instead. The tail piece stays in `current` so following
                // turns keep packing efficiently.
                var pieces = splitOversizedTurn(turn, maxWords: maxWords)
                let tail = pieces.removeLast()
                chunks.append(contentsOf: pieces)
                current.append(tail)
                currentWords = wordCount(tail)
                continue
            }
            current.append(turn)
            currentWords += turnWords
        }
        if !current.isEmpty {
            chunks.append(current.joined(separator: "\n\n"))
        }
        return chunks
    }

    /// Split one oversized turn into word-bounded pieces of at most `maxWords`.
    /// Continuation pieces are re-prefixed with the turn's speaker header so the
    /// model keeps attribution; paragraph layout inside the turn is flattened,
    /// which the summarizer doesn't need.
    static func splitOversizedTurn(_ turn: String, maxWords: Int) -> [String] {
        guard maxWords > 0 else { return [turn] }
        let words = turn.split(whereSeparator: { $0.isWhitespace })
        guard words.count > maxWords else { return [turn] }

        let continuationPrefix = speakerHeaderPrefix(turn)
        var pieces: [String] = []
        var start = 0
        while start < words.count {
            let end = min(start + maxWords, words.count)
            var piece = words[start..<end].joined(separator: " ")
            if start > 0, let continuationPrefix {
                piece = "\(continuationPrefix) \(piece)"
            }
            pieces.append(piece)
            start = end
        }
        return pieces
    }

    /// Split a span into two roughly equal halves on speaker-turn boundaries,
    /// falling back to a word split for a single oversized turn. Returns nil
    /// when the span is too small to split meaningfully.
    static func halves(_ text: String) -> (String, String)? {
        let words = wordCount(text)
        guard words >= 2 else { return nil }
        let pieces = speakerTurnChunks(text, maxWords: max(1, (words + 1) / 2))
        guard pieces.count >= 2 else { return nil }
        // Rebalance into exactly two halves by word count.
        var firstWords = 0
        var split = 0
        for (index, piece) in pieces.enumerated() {
            if firstWords >= words / 2 { split = index; break }
            firstWords += wordCount(piece)
            split = index + 1
        }
        split = min(max(split, 1), pieces.count - 1)
        return (pieces[..<split].joined(separator: "\n\n"), pieces[split...].joined(separator: "\n\n"))
    }

    private static func speakerHeaderPrefix(_ turn: String) -> String? {
        guard let firstLine = turn.components(separatedBy: "\n").first,
              hasSpeakerHeader(firstLine),
              let range = firstLine.range(of: "):") else { return nil }
        return String(firstLine[..<range.upperBound])
    }

    private static func splitOnSpeakerTurns(_ text: String) -> [String] {
        let lines = text.components(separatedBy: "\n")
        var turns: [[String]] = []
        var current: [String] = []

        for line in lines {
            if line.hasPrefix("**") && current.isEmpty == false && hasSpeakerHeader(line) {
                turns.append(current)
                current = [line]
            } else if line.hasPrefix("**") && current.isEmpty && hasSpeakerHeader(line) {
                current.append(line)
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty {
            turns.append(current)
        }

        return turns
            .map { $0.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func hasSpeakerHeader(_ line: String) -> Bool {
        // `**Speaker** (HH:MM:SS):` heuristic — sufficient to detect turn starts.
        guard line.hasPrefix("**") else { return false }
        guard let closing = line.range(of: "** (") else { return false }
        return line[closing.upperBound...].contains("):")
    }
}

// withTimeout + TimeoutError live in TranscriptRewriter.swift — both run
// on-device LanguageModelSessions that need the same stall protection.
