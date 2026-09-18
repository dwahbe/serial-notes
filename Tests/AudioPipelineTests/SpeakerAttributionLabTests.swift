import FluidAudio
import Foundation
import Testing

@testable import SerialNotes

/// Speaker-attribution measurements over replayed sessions — NOT CI tests.
///
/// A replay run with `SERIAL_DEBUG_DUMP_IDENTITY=1` leaves `debug-identity.json`
/// (the final entries the production re-attribution saw) next to each replayed
/// `system.wav`. This suite re-runs the production speaker pass over that
/// evidence — diarization, small-cluster resolution, verified re-attribution —
/// without re-running ASR, and scores it against ground truth: injected third
/// voices from `ground-truth.json`, otherwise one remote person. The report
/// never includes transcript text.
///
/// Gate: `SERIAL_ATTRIBUTION_LAB=1`. `SERIAL_LAB_RUN` is the replay output root,
/// `SERIAL_LAB_FIXTURES` the fixture root (for ground truth), and optionally
/// `SERIAL_LAB_ONLY` a single case name.
///
/// Baseline for the current rules (Sept 2026, macOS 27, M3 Pro) — compare any
/// change to the speaker pass against it. Six 10-minute 1:1 excerpts with
/// injected third voices: main-speaker entries 388/390, injected voices kept
/// apart 11/14, speaker count right 6/6. Real 1:1s of 55 and 70 minutes: all
/// 349 and 289 remote entries on one label. A known three-speaker call: three.
/// The bounded quit path (no voice checks) splits 7 of 289 entries on the
/// 70-minute 1:1. Diarizing an hour takes ~25s, the voice checks ~3s. Known
/// misses: an ASR entry spanning two voices takes the majority voice, and the
/// diarizer occasionally clusters a sub-second utterance with a brief distinct
/// voice.
@Suite("Speaker attribution lab (manual)", .serialized)
struct SpeakerAttributionLabTests {

    struct Dump: Decodable {
        struct Entry: Decodable {
            let source: String
            let speaker: String
            let text: String
            let timestamp: Double
            let end: Double
        }
        let entries: [Entry]
    }

    struct Truth: Decodable {
        struct Injection: Decodable { let start: Double; let end: Double; let voice: String }
        let remoteSpeakers: Int
        let injections: [Injection]
    }

    /// One scored strategy for one case.
    struct Score {
        let strategy: String
        var expectedRemoteSpeakers: Int?
        var mainEntries = 0
        var mainCorrect = 0
        var injectedEntries = 0
        var injectedSeparated = 0
        var injectedLabels = Set<String>()
        var remoteLabels = Set<String>()

        var line: String {
            var s = strategy.padding(toLength: 28, withPad: " ", startingAt: 0)
            s += String(format: "main %3d/%3d", mainCorrect, mainEntries)
            if injectedEntries > 0 {
                s += String(format: " | injected separated %d/%d as %@", injectedSeparated, injectedEntries,
                            injectedLabels.sorted().joined(separator: ","))
            }
            s += " | remote labels \(remoteLabels.count)"
            if let expectedRemoteSpeakers { s += " (expected \(expectedRemoteSpeakers))" }
            return s
        }
    }

    static func isInjected(_ entry: TranscriptEntry, _ truth: Truth?) -> Bool {
        let end = max(entry.end, entry.timestamp + 0.05)
        return (truth?.injections ?? []).contains { entry.timestamp < $0.end && $0.start < end }
    }

    /// Main-speaker entries should share the most common label; injected entries
    /// should carry any other label.
    static func score(_ strategy: String, entries: [TranscriptEntry], labels: [String], truth: Truth?) -> Score {
        var result = Score(strategy: strategy, expectedRemoteSpeakers: truth?.remoteSpeakers)
        var mainVotes: [String: Int] = [:]
        for (entry, label) in zip(entries, labels) where !isInjected(entry, truth) {
            mainVotes[label, default: 0] += 1
        }
        let main = mainVotes.max { $0.value < $1.value }?.key
        for (entry, label) in zip(entries, labels) {
            result.remoteLabels.insert(label)
            if isInjected(entry, truth) {
                result.injectedEntries += 1
                if label != main {
                    result.injectedSeparated += 1
                    result.injectedLabels.insert(label)
                }
            } else {
                result.mainEntries += 1
                if label == main { result.mainCorrect += 1 }
            }
        }
        return result
    }

    /// Wraps the production verifier and records each verdict for the report.
    final class TracingVerifier: VoiceVerifying, @unchecked Sendable {
        struct Call {
            let region: OfflineSpeakerCluster.Span
            let reference: [OfflineSpeakerCluster.Span]
            let verdict: VoiceVerdict
            let seconds: Double
        }

        private let base: any VoiceVerifying
        private let lock = NSLock()
        private var recorded: [Call] = []

        init(_ base: any VoiceVerifying) { self.base = base }

        var calls: [Call] { lock.withLock { recorded } }
        func reset() { lock.withLock { recorded.removeAll() } }

        func verdict(for region: OfflineSpeakerCluster.Span, reference: [OfflineSpeakerCluster.Span]) async -> VoiceVerdict {
            let start = ContinuousClock.now
            let verdict = await base.verdict(for: region, reference: reference)
            let call = Call(region: region, reference: reference, verdict: verdict, seconds: seconds(since: start))
            lock.withLock { recorded.append(call) }
            return verdict
        }
    }

    static func describe(_ verdicts: [VoiceVerdict]) -> String {
        verdicts.isEmpty ? "-" : verdicts.map {
            switch $0 {
            case .same: "S"
            case .different: "D"
            case .undecided: "?"
            }
        }.joined()
    }

    /// Each merged cluster's size, similarity to the large speakers, probe verdicts, and fate.
    static func clusterLines(
        merged: [OfflineSpeakerCluster],
        final: [OfflineSpeakerCluster],
        calls: [TracingVerifier.Call]
    ) -> String {
        let total = merged.reduce(0) { $0 + $1.evidenceSeconds }
        let large = merged.filter { !OfflineSpeakerIdentifier.isSmallCluster($0, evidenceSeconds: total) }
        var lines = ""
        for cluster in merged.sorted(by: { $0.evidenceSeconds > $1.evidenceSeconds }) {
            let small = OfflineSpeakerIdentifier.isSmallCluster(cluster, evidenceSeconds: total)
            let fate: String
            if final.contains(where: { $0.id == cluster.id }) {
                fate = small ? "kept distinct" : "large"
            } else if let first = cluster.segments.first,
                      let owner = final.first(where: { $0.segments.contains(first) }) {
                fate = "merged into \(owner.id)"
            } else {
                fate = "dropped"
            }
            let cosine = large.filter { $0.id != cluster.id }
                .map { SpeakerIdentityMatcher.cosineSimilarity(cluster.embedding, $0.embedding) }
                .max()
            let verdicts = calls.filter { call in cluster.segments.contains(call.region) }.map(\.verdict)
            let evidence = cluster.segments.filter(\.hasEvidence).reduce(0) { $0 + $1.duration }
            let span = cluster.segments.filter(\.hasEvidence)
            lines += String(
                format: "    cluster %@ %.1fs (evidence %.1fs, %.1f%% of evidence) spans %.0f-%.0fs cos %@ probes %@ -> %@\n",
                cluster.id, cluster.totalSpeechSeconds, evidence, 100 * cluster.evidenceSeconds / max(total, 1),
                span.first?.start ?? 0, span.last?.end ?? 0,
                cosine.map { String(format: "%.2f", $0) } ?? "n/a", describe(verdicts), fate
            )
        }
        return lines
    }

    @Test("Score the production speaker pass on replayed sessions")
    func scoreProduction() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SERIAL_ATTRIBUTION_LAB"] == "1", let runPath = env["SERIAL_LAB_RUN"] else { return }
        let run = URL(fileURLWithPath: runPath, isDirectory: true)
        let fixtures = env["SERIAL_LAB_FIXTURES"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let models = try await OfflineDiarizerModels.load(configuration: ModelComputePolicy.configuration())
        var report = ""

        for name in try FileManager.default.contentsOfDirectory(atPath: run.path).sorted()
        where env["SERIAL_LAB_ONLY"] == nil || env["SERIAL_LAB_ONLY"] == name {
            let caseDir = run.appendingPathComponent(name, isDirectory: true)
            guard let data = try? Data(contentsOf: caseDir.appendingPathComponent("debug-identity.json")) else { continue }
            let entries = try JSONDecoder().decode(Dump.self, from: data).entries
                .filter { $0.source == "system" }
                .map { TranscriptEntry(source: .system, speaker: $0.speaker, text: $0.text, timestamp: $0.timestamp, end: $0.end) }
            let truth = fixtures.flatMap {
                try? JSONDecoder().decode(Truth.self, from: Data(contentsOf: $0.appendingPathComponent(name).appendingPathComponent("ground-truth.json")))
            }
            let systemURL = caseDir.appendingPathComponent("system.wav")
            var section = "\n=== \(name): \(entries.count) system entries, \(truth?.injections.count ?? 0) injections ===\n"

            let diarizeStart = ContinuousClock.now
            let manager = OfflineDiarizerManager(config: OfflineSpeakerIdentifier.overSegmentationConfig(maxSpeakers: 6))
            manager.initialize(models: models)
            let result = try await manager.process(systemURL)
            let diarizeSeconds = seconds(since: diarizeStart)

            let merged = OfflineSpeakerIdentifier.merge(
                OfflineSpeakerIdentifier.clusters(from: result),
                threshold: OfflineSpeakerIdentifier.defaultMergeThreshold
            )
            let tracer = TracingVerifier(SpliceVoiceVerifier(recordingURL: systemURL, models: models))

            let resolveStart = ContinuousClock.now
            let speakers = await OfflineSpeakerIdentifier.finalSpeakers(from: result, verifier: tracer)
            let resolveSeconds = seconds(since: resolveStart)
            let clusterCalls = tracer.calls
            tracer.reset()

            let identified = speakers.map { IdentifiedSpeaker(cluster: $0, decision: .anonymous) }
            let attributeStart = ContinuousClock.now
            let attribution = await SpeakerReattribution.reattributeEntries(entries, speakers: identified, verifier: tracer)
            let attributeSeconds = seconds(since: attributeStart)
            let entryCalls = tracer.calls

            section += Self.score("production", entries: entries, labels: attribution.entries.map(\.speaker), truth: truth).line + "\n"

            // What the bounded quit path produces: no voice checks anywhere.
            let unverifiedSpeakers = await OfflineSpeakerIdentifier.finalSpeakers(from: result, verifier: nil)
            let unverified = SpeakerReattribution.reattributeEntries(
                entries, speakers: unverifiedSpeakers.map { IdentifiedSpeaker(cluster: $0, decision: .anonymous) }
            )
            section += Self.score("no voice checks (quit path)", entries: entries, labels: unverified.entries.map(\.speaker), truth: truth).line + "\n"

            section += String(
                format: "    timing: diarize %.1fs, resolve %.1fs (%d checks), attribute %.1fs (%d checks, mean %.2fs; S %d D %d ? %d)\n",
                diarizeSeconds, resolveSeconds, clusterCalls.count, attributeSeconds, entryCalls.count,
                entryCalls.isEmpty ? 0 : entryCalls.reduce(0) { $0 + $1.seconds } / Double(entryCalls.count),
                entryCalls.filter { $0.verdict == .same }.count,
                entryCalls.filter { $0.verdict == .different }.count,
                entryCalls.filter { $0.verdict == .undecided }.count
            )
            section += Self.clusterLines(merged: merged, final: speakers, calls: clusterCalls)

            // Every entry that isn't on the main label, or that should be: how it got there.
            let labeled = SpeakerReattribution.labelSpeakers(identified)
            let labels = attribution.entries.map(\.speaker)
            var votes: [String: Int] = [:]
            for (entry, label) in zip(entries, labels) where !Self.isInjected(entry, truth) { votes[label, default: 0] += 1 }
            let main = votes.max { $0.value < $1.value }?.key
            for (entry, label) in zip(entries, labels) {
                let injected = Self.isInjected(entry, truth)
                guard injected || label != main else { continue }
                let path: String
                if SpeakerReattribution.evidenceSpeaker(for: entry, among: labeled) != nil {
                    path = "evidence"
                } else {
                    let region = OfflineSpeakerCluster.Span(start: entry.timestamp, end: max(entry.end, entry.timestamp))
                    let verdicts = entryCalls.filter { $0.region == region }.map(\.verdict)
                    path = verdicts.isEmpty ? "proximity" : "checks \(Self.describe(verdicts))"
                }
                let overlapping = speakers.flatMap { speaker in
                    speaker.segments
                        .filter { $0.start < max(entry.end, entry.timestamp + 0.05) && entry.timestamp < $0.end }
                        .map { String(format: "%@ %.1f-%.1f q%.2f", speaker.id, $0.start, $0.end, $0.quality) }
                }
                section += String(format: "    %@ entry %.1f-%.1f -> %@ via %@ [%@]\n",
                                  injected ? "injected" : "main", entry.timestamp, entry.end, label, path,
                                  overlapping.joined(separator: "; "))
            }
            print(section)
            report += section
        }

        try report.write(to: run.appendingPathComponent("lab-report.txt"), atomically: true, encoding: .utf8)
    }
}

/// The production speaker pass on recordings where the true remote speaker
/// count is above one. Guards the small-cluster rules against collapsing real
/// group calls.
@Suite("Speaker count guard (manual)", .serialized)
struct SpeakerCountGuardTests {
    @Test("Final speakers on group recordings")
    func finalSpeakerCounts() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SERIAL_ATTRIBUTION_LAB"] == "1", let list = env["SERIAL_LAB_GROUP_WAVS"] else { return }
        let models = try await OfflineDiarizerModels.load(configuration: ModelComputePolicy.configuration())
        var report = ""
        for path in list.split(separator: "|").map(String.init) {
            let url = URL(fileURLWithPath: path)
            report += "\n=== \(url.deletingLastPathComponent().lastPathComponent) ===\n"
            let manager = OfflineDiarizerManager(config: OfflineSpeakerIdentifier.overSegmentationConfig(maxSpeakers: 6))
            manager.initialize(models: models)
            let result = try await manager.process(url)
            let merged = OfflineSpeakerIdentifier.merge(
                OfflineSpeakerIdentifier.clusters(from: result),
                threshold: OfflineSpeakerIdentifier.defaultMergeThreshold
            )
            let tracer = SpeakerAttributionLabTests.TracingVerifier(SpliceVoiceVerifier(recordingURL: url, models: models))
            let speakers = await OfflineSpeakerIdentifier.finalSpeakers(from: result, verifier: tracer)
            let candidates = await MainActor.run { () -> [SpeakerIdentityMatcher.Candidate] in
                let store = VoiceProfileStore()
                return (store.otherProfiles + [store.yourProfile].compactMap { $0 }).compactMap { profile in
                    store.embedding(for: profile).map { .init(profileID: profile.id, name: profile.name, embedding: $0) }
                }
            }
            let total = speakers.reduce(0) { $0 + $1.evidenceSeconds }
            report += "raw \(OfflineSpeakerIdentifier.clusters(from: result).count), merged \(merged.count), final \(speakers.count): "
                + speakers.map { String(format: "%.0fs evidence (%.0f%%)", $0.evidenceSeconds, 100 * $0.evidenceSeconds / max(total, 1)) }
                    .joined(separator: ", ")
                + "\n"
            report += SpeakerAttributionLabTests.clusterLines(merged: merged, final: speakers, calls: tracer.calls)
            let matcher = SpeakerIdentityMatcher()
            for speaker in speakers {
                let best = candidates
                    .map { ($0.name, SpeakerIdentityMatcher.cosineSimilarity(speaker.embedding, $0.embedding)) }
                    .max { $0.1 < $1.1 }
                report += String(format: "    speaker %@ (%.0fs): nearest profile %@ %.2f, decision %@\n",
                                 speaker.id, speaker.evidenceSeconds, best?.0 ?? "none", best?.1 ?? 0,
                                 String(describing: matcher.match(speaker.embedding, against: candidates)))
            }
            print(report)
        }
        if let out = env["SERIAL_LAB_RUN"] {
            try report.write(to: URL(fileURLWithPath: out).appendingPathComponent("group-guard.txt"), atomically: true, encoding: .utf8)
        }
    }
}

private func seconds(since start: ContinuousClock.Instant) -> Double {
    let d = start.duration(to: .now)
    return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
}
