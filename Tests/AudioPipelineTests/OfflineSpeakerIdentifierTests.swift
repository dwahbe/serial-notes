import FluidAudio
import Foundation
import Testing

@testable import SerialNotes

@Suite("Offline Speaker Identifier — clustering")
struct OfflineSpeakerIdentifierTests {
    private func segment(
        _ speakerId: String,
        _ start: Float,
        _ end: Float,
        embedding: [Float] = [1, 0]
    ) -> TimedSpeakerSegment {
        TimedSpeakerSegment(
            speakerId: speakerId,
            embedding: embedding,
            startTimeSeconds: start,
            endTimeSeconds: end,
            qualityScore: 1
        )
    }

    @Test("Groups segments by speaker, sorted by id")
    func groupsBySpeaker() {
        let result = DiarizationResult(
            segments: [
                segment("1", 5, 7),
                segment("0", 0, 2),
                segment("1", 9, 12),
                segment("0", 3, 4),
            ],
            speakerDatabase: ["0": [1, 0], "1": [0, 1]]
        )
        let clusters = OfflineSpeakerIdentifier.clusters(from: result)
        #expect(clusters.map(\.id) == ["0", "1"])
        #expect(clusters[0].segments.count == 2)
        #expect(clusters[1].segments.count == 2)
    }

    @Test("Spans are sorted and total speech time is summed")
    func sortsSpansAndSumsDuration() {
        let result = DiarizationResult(
            segments: [segment("0", 9, 12), segment("0", 0, 2)],
            speakerDatabase: ["0": [1, 0]]
        )
        let cluster = OfflineSpeakerIdentifier.clusters(from: result)[0]
        #expect(cluster.segments.first?.start == 0)
        #expect(cluster.segments.last?.start == 9)
        #expect(abs(cluster.totalSpeechSeconds - 5) < 1e-6) // (2-0) + (12-9)
    }

    @Test("Prefers the speakerDatabase centroid over the per-segment embedding")
    func prefersCentroid() {
        let result = DiarizationResult(
            segments: [segment("0", 0, 2, embedding: [9, 9])],
            speakerDatabase: ["0": [1, 0]]
        )
        let cluster = OfflineSpeakerIdentifier.clusters(from: result)[0]
        #expect(cluster.embedding == [1, 0])
    }

    @Test("Falls back to the first segment embedding when no centroid is published")
    func fallsBackToSegmentEmbedding() {
        let result = DiarizationResult(
            segments: [segment("0", 0, 2, embedding: [0, 1])],
            speakerDatabase: nil
        )
        let cluster = OfflineSpeakerIdentifier.clusters(from: result)[0]
        #expect(cluster.embedding == [0, 1])
    }

    // MARK: - merge (over-segment → merge strategy)

    private func cluster(_ id: String, _ embedding: [Float], speechSeconds: Double) -> OfflineSpeakerCluster {
        OfflineSpeakerCluster(id: id, embedding: embedding, segments: [.init(start: 0, end: speechSeconds)])
    }

    @Test("merge collapses same-speaker fragments, keeps distinct speakers")
    func mergeCollapsesFragments() {
        // a + a2 share a direction (cosine 1) → merge; b is orthogonal → stays.
        let merged = OfflineSpeakerIdentifier.merge(
            [cluster("a", [1, 0], speechSeconds: 100),
             cluster("a2", [1, 0], speechSeconds: 50),
             cluster("b", [0, 1], speechSeconds: 80)],
            threshold: 0.5)
        #expect(merged.count == 2)
        let biggest = merged.max(by: { $0.totalSpeechSeconds < $1.totalSpeechSeconds })!
        #expect(abs(biggest.totalSpeechSeconds - 150) < 1e-6) // 100 + 50 combined
    }

    @Test("merge keeps distinct speakers separate")
    func mergeKeepsDistinct() {
        let merged = OfflineSpeakerIdentifier.merge(
            [cluster("a", [1, 0], speechSeconds: 30),
             cluster("b", [0, 1], speechSeconds: 30),
             cluster("c", [-1, 0], speechSeconds: 30)],
            threshold: 0.5)
        #expect(merged.count == 3)
    }

    @Test("merged cluster unions and time-sorts segments")
    func mergeCombinesSegments() {
        let a = OfflineSpeakerCluster(id: "a", embedding: [1, 0], segments: [.init(start: 10, end: 20)])
        let b = OfflineSpeakerCluster(id: "b", embedding: [1, 0], segments: [.init(start: 0, end: 5)])
        let merged = OfflineSpeakerIdentifier.merge([a, b], threshold: 0.5)
        #expect(merged.count == 1)
        #expect(merged[0].segments.map(\.start) == [0, 10])
    }

    @Test("merge threshold is inclusive")
    func mergeThresholdIsInclusive() {
        let merged = OfflineSpeakerIdentifier.merge(
            [cluster("a", [1, 0], speechSeconds: 30),
             cluster("b", [0.5, 0.8660254], speechSeconds: 30)],
            threshold: 0.5)
        #expect(merged.count == 1)
    }

    @Test("Diarizer quality scores travel with each span")
    func spansCarryQuality() {
        let result = DiarizationResult(segments: [
            TimedSpeakerSegment(speakerId: "0", embedding: [1, 0], startTimeSeconds: 0, endTimeSeconds: 2, qualityScore: 1),
            TimedSpeakerSegment(speakerId: "0", embedding: [1, 0], startTimeSeconds: 3, endTimeSeconds: 3.4, qualityScore: 0),
        ])
        let spans = OfflineSpeakerIdentifier.clusters(from: result)[0].segments
        #expect(spans.map(\.quality) == [1, 0])
        #expect(spans.map(\.hasEvidence) == [true, false])
    }

    // MARK: - small-cluster resolution

    private func cluster(_ id: String, _ embedding: [Float], from start: Double, to end: Double) -> OfflineSpeakerCluster {
        OfflineSpeakerCluster(id: id, embedding: embedding, segments: [.init(start: start, end: end)])
    }

    /// Unit vector at a chosen cosine from [1, 0], so tests read as similarities.
    private func embedding(cosine: Float) -> [Float] {
        [cosine, (1 - cosine * cosine).squareRoot()]
    }

    /// Scripted verifier: returns `verdict` for every probe and counts calls.
    private final class ScriptedVerifier: VoiceVerifying, @unchecked Sendable {
        let answer: VoiceVerdict
        private let lock = NSLock()
        private var count = 0
        init(_ answer: VoiceVerdict) { self.answer = answer }
        var calls: Int { lock.withLock { count } }
        func verdict(for region: OfflineSpeakerCluster.Span, reference: [OfflineSpeakerCluster.Span]) async -> VoiceVerdict {
            lock.withLock { count += 1 }
            return answer
        }
    }

    @Test("The voice-similarity bars are ordered below the merge bar")
    func thresholdsAreOrdered() {
        #expect(OfflineSpeakerIdentifier.differentVoiceCosine < OfflineSpeakerIdentifier.sameVoiceCosine)
        #expect(OfflineSpeakerIdentifier.sameVoiceCosine < OfflineSpeakerIdentifier.defaultMergeThreshold)
    }

    @Test("Small-cluster fate by similarity band and verdicts", arguments: [
        // Similar enough: merge whatever the checks say.
        (Float(0.45), 0, 3, OfflineSpeakerIdentifier.SmallClusterFate.merge),
        // Ambiguous band: only unanimous, repeated "different" keeps it apart.
        (0.37, 1, 1, .merge),   // the 70-minute 1:1's phantom: one unclear, one each way
        (0.33, 2, 1, .merge),
        (0.30, 0, 1, .merge),
        (0.30, 0, 0, .merge),
        (0.32, 0, 2, .keep),
        (0.25, 0, 3, .keep),
        // Dissimilar: the majority decides, and nothing verified drops it.
        (0.07, 1, 2, .keep),
        (0.10, 1, 1, .keep),
        (0.10, 2, 1, .merge),
        (0.05, 0, 0, .drop),
    ])
    func smallClusterFate(cosine: Float, same: Int, different: Int, expected: OfflineSpeakerIdentifier.SmallClusterFate) {
        #expect(OfflineSpeakerIdentifier.smallClusterFate(cosine: cosine, same: same, different: different) == expected)
    }

    @Test("A small cluster that resembles a large speaker joins it without a voice check")
    func similarFragmentMergesWithoutVerification() async {
        let verifier = ScriptedVerifier(.different)
        let resolved = await OfflineSpeakerIdentifier.resolveSmallClusters(
            [cluster("main", [1, 0], from: 10, to: 610),
             cluster("greeting", embedding(cosine: 0.45), from: 0, to: 4)],
            verifier: verifier
        )
        #expect(resolved.count == 1)
        #expect(resolved[0].segments.map(\.start) == [0, 10])
        #expect(verifier.calls == 0)
    }

    @Test("A brief distinct voice stays its own speaker when the voice check says different")
    func distinctBriefVoiceIsKept() async {
        let resolved = await OfflineSpeakerIdentifier.resolveSmallClusters(
            [cluster("main", [1, 0], from: 0, to: 600),
             cluster("guest", embedding(cosine: 0.05), from: 600, to: 609)],
            verifier: ScriptedVerifier(.different)
        )
        #expect(Set(resolved.map(\.id)) == ["main", "guest"])
    }

    @Test("A dissimilar fragment the voice check calls the same voice is merged")
    func verifiedSameVoiceMerges() async {
        let resolved = await OfflineSpeakerIdentifier.resolveSmallClusters(
            [cluster("main", [1, 0], from: 0, to: 600),
             cluster("excited", embedding(cosine: 0.15), from: 600, to: 620)],
            verifier: ScriptedVerifier(.same)
        )
        #expect(resolved.map(\.id) == ["main"])
        #expect(abs(resolved[0].totalSpeechSeconds - 620) < 1e-6)
    }

    @Test("In the ambiguous band a single \"different\" probe is not enough to split a speaker")
    func ambiguousBandNeedsRepeatedDifferent() async {
        let oneProbe = await OfflineSpeakerIdentifier.resolveSmallClusters(
            [cluster("main", [1, 0], from: 0, to: 600),
             cluster("laugh", embedding(cosine: 0.35), from: 600, to: 612)],
            verifier: ScriptedVerifier(.different)
        )
        #expect(oneProbe.map(\.id) == ["main"])

        let threeProbes = OfflineSpeakerCluster(
            id: "guest", embedding: embedding(cosine: 0.35),
            segments: [.init(start: 600, end: 604), .init(start: 610, end: 614), .init(start: 620, end: 624)]
        )
        let kept = await OfflineSpeakerIdentifier.resolveSmallClusters(
            [cluster("main", [1, 0], from: 0, to: 600), threeProbes],
            verifier: ScriptedVerifier(.different)
        )
        #expect(Set(kept.map(\.id)) == ["main", "guest"])
    }

    @Test("With no verdict, a fragment merges only above the different-voice bar")
    func undecidedUsesFallbackBar() async {
        let near = await OfflineSpeakerIdentifier.resolveSmallClusters(
            [cluster("main", [1, 0], from: 0, to: 600), cluster("near", embedding(cosine: 0.25), from: 600, to: 605)],
            verifier: ScriptedVerifier(.undecided)
        )
        #expect(near.map(\.id) == ["main"])
        #expect(abs(near[0].totalSpeechSeconds - 605) < 1e-6)

        let far = await OfflineSpeakerIdentifier.resolveSmallClusters(
            [cluster("main", [1, 0], from: 0, to: 600), cluster("far", embedding(cosine: 0.05), from: 600, to: 605)],
            verifier: ScriptedVerifier(.undecided)
        )
        // Neither merged nor kept: its entries are resolved one by one.
        #expect(far.map(\.id) == ["main"])
        #expect(abs(far[0].totalSpeechSeconds - 600) < 1e-6)
    }

    @Test("Zero-evidence spans are never used as voice-check probes")
    func probesRequireEvidence() async {
        let verifier = ScriptedVerifier(.different)
        let noEvidence = OfflineSpeakerCluster(id: "ghost", embedding: embedding(cosine: 0.05),
                                               segments: [.init(start: 600, end: 610, quality: 0)])
        let resolved = await OfflineSpeakerIdentifier.resolveSmallClusters(
            [cluster("main", [1, 0], from: 0, to: 600), noEvidence],
            verifier: verifier
        )
        #expect(verifier.calls == 0)
        #expect(resolved.map(\.id) == ["main"])
    }

    @Test("A speaker who talks past both small-cluster limits is never second-guessed")
    func largeSpeakersAreUntouched() async {
        let verifier = ScriptedVerifier(.same)
        let resolved = await OfflineSpeakerIdentifier.resolveSmallClusters(
            [cluster("a", [1, 0], from: 0, to: 600),
             cluster("b", embedding(cosine: 0.1), from: 600, to: 700)],
            verifier: verifier
        )
        #expect(Set(resolved.map(\.id)) == ["a", "b"])
        #expect(verifier.calls == 0)
    }

    @Test("With no large speaker to compare against, every cluster stands")
    func allSmallClustersStand() async {
        let resolved = await OfflineSpeakerIdentifier.resolveSmallClusters(
            [cluster("a", [1, 0], from: 0, to: 10), cluster("b", [0, 1], from: 10, to: 15)],
            verifier: ScriptedVerifier(.same)
        )
        #expect(resolved.count == 2)
    }

    @Test("A fragment with no usable embedding is handled, not crashed on")
    func emptyEmbeddingFragment() async {
        let resolved = await OfflineSpeakerIdentifier.resolveSmallClusters(
            [cluster("main", [1, 0], from: 0, to: 600), cluster("blank", [], from: 600, to: 602)],
            verifier: ScriptedVerifier(.undecided)
        )
        #expect(resolved.map(\.id) == ["main"])
    }

    @Test("Size is evidence-backed speech: the no-evidence default can't make a phantom look large")
    func paddedClusterIsSmall() async {
        // Measured on a three-speaker call: 34.5 s of spans, 7.8 s with evidence.
        let phantom = OfflineSpeakerCluster(
            id: "default", embedding: embedding(cosine: 0.12),
            segments: [.init(start: 600, end: 607.8), .init(start: 700, end: 726.7, quality: 0)]
        )
        #expect(abs(phantom.totalSpeechSeconds - 34.5) < 1e-6)
        #expect(abs(phantom.evidenceSeconds - 7.8) < 1e-6)
        #expect(OfflineSpeakerIdentifier.isSmallCluster(phantom, evidenceSeconds: 607.8))

        let resolved = await OfflineSpeakerIdentifier.resolveSmallClusters(
            [cluster("main", [1, 0], from: 0, to: 600), phantom],
            verifier: ScriptedVerifier(.undecided)
        )
        #expect(resolved.map(\.id) == ["main"])
    }

    @Test("Final speakers are ordered by evidence-backed speech")
    func finalSpeakersOrderByEvidence() async {
        let result = DiarizationResult(
            segments: [
                TimedSpeakerSegment(speakerId: "0", embedding: [1, 0], startTimeSeconds: 0, endTimeSeconds: 5, qualityScore: 1),
                TimedSpeakerSegment(speakerId: "0", embedding: [1, 0], startTimeSeconds: 5, endTimeSeconds: 25, qualityScore: 0),
                TimedSpeakerSegment(speakerId: "1", embedding: [0, 1], startTimeSeconds: 30, endTimeSeconds: 40, qualityScore: 1),
            ],
            speakerDatabase: ["0": [1, 0], "1": [0, 1]]
        )
        let speakers = await OfflineSpeakerIdentifier.finalSpeakers(from: result, verifier: nil)
        #expect(speakers.map(\.id) == ["1", "0"])
    }
}
