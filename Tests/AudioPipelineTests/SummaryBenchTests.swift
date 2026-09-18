import Foundation
import Testing

@testable import SerialNotes

/// Measures the summary stage alone against a finished transcript — NOT CI tests.
///
/// `MeetingReplayTests` re-runs the whole pipeline, which spends minutes on ASR
/// before the summarizer sees a word. This suite reads a `transcript.md` that
/// already exists, feeds its entry body to `SummaryPipeline` once per
/// (input budget, request deadline) pair, and reports what each pairing costs
/// and produces. That is the only way to tune the budget: latency depends on
/// real meeting text, so synthetic input measures the wrong thing.
///
/// Gate: `SERIAL_SUMMARY_BENCH=1`, with `SERIAL_BENCH_TRANSCRIPT` pointing at a
/// `transcript.md`. Optional: `SERIAL_BENCH_PAIRS` as `tokens:seconds` pairs
/// (default `1500:15,2500:22,3500:30`) and `SERIAL_BENCH_OUT` for a report file.
///
/// **The report contains meeting text** — it is the summaries themselves, which
/// is the point. Write it outside the repo, like every other replay artifact.
@Suite("Summary bench (manual)", .serialized)
struct SummaryBenchTests {

    struct Run {
        let budgetTokens: Int
        let deadline: Duration
        let seconds: Double
        let result: SummaryResult
    }

    /// The transcript body the app would summarize: everything from the first
    /// speaker entry on, so an already-spliced summary can't summarize itself.
    static func entryBody(of transcript: String) -> String {
        let lines = transcript.components(separatedBy: "\n")
        guard let first = lines.firstIndex(where: { TranscriptFormatter.parseEntryHeader($0) != nil }) else { return "" }
        return lines[first...].joined(separator: "\n")
    }

    private static let stopWords: Set<String> = [
        "the", "a", "an", "and", "or", "but", "to", "of", "in", "on", "for", "with", "that", "this",
        "is", "are", "was", "were", "be", "been", "will", "would", "should", "could", "it", "its",
        "they", "them", "their", "he", "she", "his", "her", "we", "our", "you", "your", "i", "as",
        "at", "by", "from", "about", "into", "over", "after", "before", "then", "than", "so", "not",
    ]

    static func contentWords(_ text: String) -> Set<String> {
        Set(
            text.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count > 2 && !stopWords.contains($0) }
        )
    }

    /// Share of a summary's content words that appear in the transcript. A rough
    /// hallucination probe: the model paraphrases, so this never reaches 1.0, but
    /// a run that drops well below its peers is inventing vocabulary.
    static func grounding(_ summary: [String], in transcript: String) -> Double {
        let source = contentWords(transcript)
        let words = summary.flatMap { Array(contentWords($0)) }
        guard !words.isEmpty else { return 0 }
        return Double(words.filter { source.contains($0) }.count) / Double(words.count)
    }

    static func overlap(_ a: [String], _ b: [String]) -> Double {
        let (x, y) = (contentWords(a.joined(separator: " ")), contentWords(b.joined(separator: " ")))
        guard !x.isEmpty || !y.isEmpty else { return 1 }
        return Double(x.intersection(y).count) / Double(x.union(y).count)
    }

    static func line(_ run: Run, transcript: String) -> String {
        let d = run.result.diagnostics
        let bullets = run.result.summary
        let words = bullets.reduce(0) { $0 + $1.split(separator: " ").count }
        return String(
            format: "%5d tokens / %2ds deadline: %5.1fs wall, %5.1fs model | %2d requests, %d sections, %d splits, %d timeouts, %d refusals (%d recovered), %d other | summary %@ %d bullets (%d words, grounding %.2f) | actions %@ %d",
            run.budgetTokens, Int(run.deadline.components.seconds), run.seconds, d?.modelSeconds ?? 0,
            d?.requests ?? 0, d?.sections ?? 0, d?.splits ?? 0, d?.timeouts ?? 0,
            d?.refusals ?? 0, d?.plainTextRecoveries ?? 0, d?.otherFailures ?? 0,
            d.map { String(describing: $0.summaryStatus) } ?? "-", bullets.count, words,
            grounding(bullets, in: transcript),
            d.map { String(describing: $0.actionItemsStatus) } ?? "-", run.result.actionItems.count
        )
    }

    @Test("Summarize one transcript at several request budgets")
    func benchBudgets() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SERIAL_SUMMARY_BENCH"] == "1", let path = env["SERIAL_BENCH_TRANSCRIPT"] else { return }
        let transcript = try String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8)
        let body = Self.entryBody(of: transcript)
        guard !body.isEmpty else {
            Issue.record("no speaker entries in \(path)")
            return
        }
        let pairs = (env["SERIAL_BENCH_PAIRS"] ?? "1500:15,2500:22,3500:30")
            .split(separator: ",")
            .compactMap { pair -> (Int, Duration)? in
                let parts = pair.split(separator: ":")
                guard let tokens = Int(parts.first ?? ""), let seconds = Int(parts.last ?? "") else { return nil }
                return (tokens, .seconds(seconds))
            }

        var report = "transcript: \(URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent)\n"
        report += "input: \(body.split(separator: " ").count) words\n"
        var runs: [Run] = []
        for (tokens, deadline) in pairs {
            let pipeline = SummaryPipeline(
                model: FoundationModelsSummaryModel(requestTimeout: deadline),
                requestInputTokens: tokens
            )
            let start = ContinuousClock.now
            let result = await pipeline.summarize(transcript: body, generateSummary: true, generateActionItems: true)
            let elapsed = start.duration(to: .now)
            let run = Run(
                budgetTokens: tokens,
                deadline: deadline,
                seconds: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
                result: result
            )
            runs.append(run)
            let line = Self.line(run, transcript: body)
            print("[bench] " + line)
            report += "\n" + line + "\n"
        }

        for (a, b) in zip(runs, runs.dropFirst()) {
            report += String(format: "overlap %d vs %d: %.2f of summary vocabulary shared\n",
                             a.budgetTokens, b.budgetTokens, Self.overlap(a.result.summary, b.result.summary))
        }
        for run in runs {
            report += "\n=== \(run.budgetTokens) tokens / \(run.deadline) ===\n"
            report += run.result.summary.map { "- \($0)" }.joined(separator: "\n") + "\n"
            report += run.result.actionItems.map { "- [\($0.owner ?? "unassigned")] \($0.task)" }.joined(separator: "\n") + "\n"
        }
        if let out = env["SERIAL_BENCH_OUT"] {
            try report.write(to: URL(fileURLWithPath: out), atomically: true, encoding: .utf8)
        }
        #expect(!runs.isEmpty)
    }
}
