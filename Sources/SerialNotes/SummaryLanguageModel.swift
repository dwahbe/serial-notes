import Foundation
@preconcurrency import FoundationModels

/// Which bullet schema a summary request uses.
enum SummaryBulletRequest: Sendable, Equatable {
    /// One section of a longer meeting: up to 3 bullets.
    case section
    /// A whole meeting, or the final reduce over section bullets: 3 to 6 bullets.
    case meeting
}

/// The model calls the summary pipeline makes. A seam so the orchestration —
/// chunking, refusal recovery, splitting, reduce levels, coverage — can be
/// tested deterministically without the on-device model.
///
/// Every request must be bounded by a deadline and must cancel the underlying
/// model work when that deadline passes. On macOS 27 the on-device model stops
/// promptly when its task is cancelled, while an abandoned-but-running request
/// roughly doubles the latency of the next one.
protocol SummaryLanguageModel: Sendable {
    /// Measured tokens for `text`, or nil where this OS can't count them.
    func tokenCount(_ text: String) async -> Int?

    /// Bullets for `prompt`. With `plainText`, the request asks for a plain
    /// bulleted reply under permissive content-transformation guardrails and
    /// parses it — the recovery path for refused structured requests.
    func bullets(_ prompt: String, request: SummaryBulletRequest, plainText: Bool) async -> ModelRequestOutcome<[String]>

    /// Action items for `prompt`, structured or plain text as above.
    func actionItems(_ prompt: String, plainText: Bool) async -> ModelRequestOutcome<[ActionItem]>

    /// Load model assets ahead of the real calls.
    func prewarm() async

    /// Which model variant and context window served the requests, where the
    /// OS reports them.
    func modelDescription() async -> (variant: String?, contextSize: Int?)
}

/// Production `SummaryLanguageModel` over Apple's on-device Foundation Models.
struct FoundationModelsSummaryModel: SummaryLanguageModel {
    /// Per-request deadline, injectable alongside the pipeline's input budget so
    /// `SummaryBenchTests` can measure bigger-chunk/longer-deadline pairs. The
    /// deadline cancels the request.
    ///
    /// A request capped at `SummaryPipeline.defaultRequestInputTokens` finished
    /// well inside 15s on an idle M3 Pro, so this is headroom for a slower
    /// machine rather than a working limit: a timeout splits the span and
    /// re-asks, which costs more than simply waiting for a slow answer.
    let requestTimeout: Duration

    init(requestTimeout: Duration = FoundationModelsSummaryModel.defaultRequestTimeout) {
        self.requestTimeout = requestTimeout
    }

    static let defaultRequestTimeout: Duration = .seconds(25)

    static let sectionSummaryInstructions = """
        You write concise meeting notes from speaker-labeled transcripts. \
        Summarize this section of a meeting in up to 3 short bullet points \
        capturing the main topics, decisions, and outcomes. Each bullet is one \
        plain sentence. Do not invent details not present in the transcript. \
        Do not include action items here — those are handled separately.
        """

    static let meetingSummaryInstructions = """
        You write concise meeting summaries from speaker-labeled transcripts. \
        Produce 3 to 6 short bullet points capturing the main topics, decisions, \
        and outcomes. Each bullet is one plain sentence. Do not invent details \
        not present in the transcript. Do not include action items here — those \
        are handled separately.
        """

    static let actionItemInstructions = """
        You extract final, concrete action items from speaker-labeled meeting \
        transcripts. An action item is future work someone committed to after \
        the meeting, not an in-meeting facilitation step, discussion prompt, \
        draft idea, or already-completed activity. Prefer the final decision \
        or assignment over earlier brainstorming. Merge repeated mentions and \
        near-duplicates into one clear item. If the transcript assigns one task \
        to a group, return one group-owned item rather than one item per person. \
        Preserve deadlines when stated. For each item, set 'owner' only when \
        the transcript explicitly names the responsible person or group — \
        otherwise leave 'owner' empty. Do not infer owners from context. Return \
        a short list; return an empty list when nothing was committed to.
        """

    static let plainBulletFormat = " Reply with only the bullets, one per line, each line starting with '- '."
    static let plainActionFormat = """
         Reply with only the action items, one per line, each line starting with '- '. \
        When the transcript names who is responsible, write the line as '- [Owner] task'. \
        If nothing was committed to, reply with exactly NONE.
        """

    /// Structured (@Generable) requests on ordinary personal conversation can be
    /// refused outright ("May contain sensitive content"), deterministically and
    /// under either guardrail setting. The same text as a plain-text request
    /// with permissive transformation guardrails succeeded on every refused
    /// passage of a real meeting (5 of 5 summaries, 5 of 5 action lists). Apple
    /// documents that mode as relaxing guardrails for `String` output only.
    private static var permissiveModel: SystemLanguageModel {
        SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    }

    func tokenCount(_ text: String) async -> Int? {
        guard #available(macOS 26.4, *) else { return nil }
        return try? await SystemLanguageModel.default.tokenCount(for: text)
    }

    func bullets(_ prompt: String, request: SummaryBulletRequest, plainText: Bool) async -> ModelRequestOutcome<[String]> {
        do {
            if plainText {
                let instructions = (request == .section ? Self.sectionSummaryInstructions : Self.meetingSummaryInstructions)
                    + Self.plainBulletFormat
                let reply = try await withTimeout(requestTimeout) {
                    try await LanguageModelSession(model: Self.permissiveModel, instructions: instructions)
                        .respond(to: prompt).content
                }
                switch PlainTextModelOutput.bullets(reply) {
                case .items(let bullets): return .success(bullets)
                case .refusal: return .failure(.refused)
                case .unusable: return .failure(.other)
                }
            }
            switch request {
            case .section:
                let bullets = try await withTimeout(requestTimeout) {
                    try await LanguageModelSession(instructions: Self.sectionSummaryInstructions)
                        .respond(to: prompt, generating: SectionSummary.self).content.bullets
                }
                return .success(bullets)
            case .meeting:
                let bullets = try await withTimeout(requestTimeout) {
                    try await LanguageModelSession(instructions: Self.meetingSummaryInstructions)
                        .respond(to: prompt, generating: MeetingSummary.self).content.bullets
                }
                return .success(bullets)
            }
        } catch {
            return .failure(ModelRequestFailure(error))
        }
    }

    func actionItems(_ prompt: String, plainText: Bool) async -> ModelRequestOutcome<[ActionItem]> {
        do {
            if plainText {
                let reply = try await withTimeout(requestTimeout) {
                    try await LanguageModelSession(
                        model: Self.permissiveModel,
                        instructions: Self.actionItemInstructions + Self.plainActionFormat
                    ).respond(to: prompt).content
                }
                switch PlainTextModelOutput.actionItems(reply) {
                case .items(let items): return .success(items)
                case .refusal: return .failure(.refused)
                case .unusable: return .failure(.other)
                }
            }
            let items = try await withTimeout(requestTimeout) {
                try await LanguageModelSession(instructions: Self.actionItemInstructions)
                    .respond(to: prompt, generating: GeneratedActionItemList.self).content.items
            }
            return .success(items.map { ActionItem(task: $0.task, owner: $0.owner) })
        } catch {
            return .failure(ModelRequestFailure(error))
        }
    }

    func prewarm() async {
        // Throwaway sessions: model residency is process-wide, which is where the
        // cold-start cost is. A prompt-prefix cache is per session, so it can't
        // carry over to the fresh session each request uses.
        LanguageModelSession(instructions: Self.sectionSummaryInstructions).prewarm()
        LanguageModelSession(instructions: Self.actionItemInstructions).prewarm()
    }

    func modelDescription() async -> (variant: String?, contextSize: Int?) {
        let model = SystemLanguageModel.default
        #if canImport(FoundationModels, _version: 2.0)
        if #available(macOS 27.0, *) {
            return (model.variant.displayName, model.contextSize)
        }
        #endif
        return (nil, nil)
    }
}

/// Parsers for plain-text model replies. Pure, so the formats the model
/// actually produces can be pinned by tests.
enum PlainTextModelOutput {
    enum Parsed<Item: Equatable & Sendable>: Equatable, Sendable {
        case items([Item])
        /// The model declined in prose instead of throwing.
        case refusal
        /// Nothing usable could be read from the reply.
        case unusable
    }

    /// Bullet lines, tolerating the markers and doubling the model emits
    /// ("- - text", "• text", "1. text") and ignoring any preamble line.
    static func bullets(_ reply: String) -> Parsed<String> {
        if looksLikeRefusal(reply) { return .refusal }
        let items = markedLines(reply)
        return items.isEmpty ? .unusable : .items(items)
    }

    /// Action item lines: "- [Owner] task", "- task", or NONE for an
    /// intentionally empty list.
    static func actionItems(_ reply: String) -> Parsed<ActionItem> {
        if looksLikeRefusal(reply) { return .refusal }
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if isNone(trimmed) { return .items([]) }
        let lines = markedLines(reply)
        if lines.count == 1, isNone(lines[0]) { return .items([]) }
        let items = lines.compactMap { line -> ActionItem? in
            guard !isNone(line) else { return nil }
            if line.hasPrefix("["), let close = line.firstIndex(of: "]") {
                let owner = line[line.index(after: line.startIndex)..<close].trimmingCharacters(in: .whitespaces)
                let task = line[line.index(after: close)...].trimmingCharacters(in: CharacterSet(charactersIn: " :-—–"))
                guard !task.isEmpty else { return nil }
                return ActionItem(task: task, owner: owner.isEmpty ? nil : owner)
            }
            return ActionItem(task: line, owner: nil)
        }
        return items.isEmpty ? .unusable : .items(items)
    }

    private static func isNone(_ s: String) -> Bool {
        let core = s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        return core.caseInsensitiveCompare("none") == .orderedSame
    }

    private static func markedLines(_ reply: String) -> [String] {
        reply.split(whereSeparator: \.isNewline).compactMap { raw -> String? in
            var line = raw.trimmingCharacters(in: .whitespaces)
            var marked = false
            while true {
                if let first = line.first, first == "-" || first == "*" || first == "•" {
                    line.removeFirst()
                    line = line.trimmingCharacters(in: .whitespaces)
                    marked = true
                } else if let match = line.range(of: #"^\d+[.)]\s+"#, options: .regularExpression) {
                    line.removeSubrange(match)
                    marked = true
                } else {
                    break
                }
            }
            guard marked, !line.isEmpty else { return nil }
            return line
        }
    }

    private static func looksLikeRefusal(_ reply: String) -> Bool {
        let head = reply.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix(120)
        return ["i'm sorry", "i am sorry", "sorry, but", "i cannot", "i can't", "i can’t",
                "i am unable", "i'm unable", "i’m unable", "i won't", "i will not"]
            .contains { head.hasPrefix($0) }
    }
}
