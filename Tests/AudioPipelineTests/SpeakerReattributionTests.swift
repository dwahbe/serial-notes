import Foundation
import Testing

@testable import SerialNotes

@Suite("Speaker re-attribution")
struct SpeakerReattributionTests {
    private func speaker(_ id: String, _ span: (Double, Double), _ decision: SpeakerIdentityMatcher.Decision) -> IdentifiedSpeaker {
        IdentifiedSpeaker(
            cluster: OfflineSpeakerCluster(id: id, embedding: [1, 0], segments: [.init(start: span.0, end: span.1)]),
            decision: decision)
    }

    @Test("Labels confirmed by name and anonymous as Person N")
    func labelsSpeakers() {
        let labeled = SpeakerReattribution.labelSpeakers([
            speaker("A", (0, 30), .confirmed(profileID: UUID(), name: "Jake", similarity: 0.9)),
            speaker("B", (50, 70), .anonymous),
            speaker("C", (80, 90), .suggested(profileID: UUID(), name: "Sam", similarity: 0.5)),
        ])
        #expect(labeled.map(\.label) == ["Jake", "Person 1", "Person 2"])
    }

    @Test("Picks the covering speaker, nearby gaps, and leaves long gaps alone")
    func picksSpeaker() {
        let labeled = SpeakerReattribution.labelSpeakers([
            speaker("A", (0, 30), .confirmed(profileID: UUID(), name: "Jake", similarity: 0.9)),
            speaker("B", (50, 70), .anonymous),
        ])
        #expect(SpeakerReattribution.speaker(at: 10, among: labeled)?.label == "Jake")       // covered
        #expect(SpeakerReattribution.speaker(at: 60, among: labeled)?.label == "Person 1")    // covered
        #expect(SpeakerReattribution.speaker(at: 31, among: labeled)?.label == "Jake")          // nearby gap
        #expect(SpeakerReattribution.speaker(at: 100, among: labeled) == nil)                    // do not force-label
    }

    @Test("Re-attributes system entries by time; leaves mic + summary alone")
    func reattributes() {
        // Streaming merged both remote people into "Person 1". Offline split them:
        // Jake speaks 0–30s, an anonymous guest 50–70s.
        let transcript = """
        ## Summary

        Person 1 discussed the launch.

        **You** (00:00:05): Hi everyone.

        **Person 1** (00:00:10): I'm Jake, glad to be here.

        **Person 1** (00:01:00): And I'm the other guest.
        """
        let speakers = [
            speaker("A", (0, 30), .confirmed(profileID: UUID(), name: "Jake", similarity: 0.96)),
            speaker("B", (50, 70), .anonymous),
        ]
        let out = SpeakerReattribution.reattribute(transcript: transcript, speakers: speakers, micLabels: ["You"])
        #expect(out.contains("**Jake** (00:00:10): I'm Jake"))      // 10s → Jake
        #expect(out.contains("**Person 1** (00:01:00): And I'm"))   // 60s → anonymous guest
        #expect(out.contains("**You** (00:00:05): Hi everyone."))   // mic untouched
        #expect(out.contains("Person 1 discussed the launch."))     // summary prose untouched
        #expect(!out.contains("**Person 1** (00:00:10)"))           // the 10s entry was relabeled
    }

    @Test("Re-attributes exact system timings without relabeling mic entries")
    func reattributesExactEntries() {
        // Markdown would truncate 10.9 to 10. The in-memory ASR timing must still
        // choose Sam, whose turn begins at 10.8.
        let speakers = [
            speaker("A", (0, 10.8), .confirmed(profileID: UUID(), name: "Jake", similarity: 0.96)),
            speaker("B", (10.8, 30), .confirmed(profileID: UUID(), name: "Sam", similarity: 0.96)),
        ]
        let entries = [
            TranscriptEntry(source: .system, speaker: "Person 1", text: "Late turn", timestamp: 10.9),
            TranscriptEntry(source: .mic, speaker: "You", text: "My turn", timestamp: 10.9),
        ]

        let out = SpeakerReattribution.reattribute(entries, speakers: speakers)
        #expect(out[0].speaker == "Sam")
        #expect(out[1].speaker == "You")
    }

    @Test("Uncovered system entries move into a disjoint leftover namespace")
    func uncoveredSystemEntriesUseLeftoverNamespace() {
        let speakers = [
            speaker("A", (0, 10), .anonymous),
        ]
        let entries = [
            TranscriptEntry(source: .system, speaker: "Person 1", text: "Covered", timestamp: 5),
            TranscriptEntry(source: .system, speaker: "Person 1", text: "Far gap one", timestamp: 30),
            TranscriptEntry(source: .system, speaker: "Person 1", text: "Far gap two", timestamp: 35),
            TranscriptEntry(source: .mic, speaker: "You", text: "Mic stays put", timestamp: 35),
        ]

        let result = SpeakerReattribution.reattributeEntries(entries, speakers: speakers)

        #expect(result.entries[0].speaker == "Person 1") // offline namespace
        #expect(result.entries[1].speaker == "Unknown speaker 1")
        #expect(result.entries[2].speaker == "Unknown speaker 1")
        #expect(result.entries[3].speaker == "You")
        #expect(result.leftoverLabelsByOriginalLabel == ["Person 1": "Unknown speaker 1"])
    }

    // MARK: - evidence and voice checks

    private func speaker(_ id: String, spans: [OfflineSpeakerCluster.Span]) -> IdentifiedSpeaker {
        IdentifiedSpeaker(cluster: OfflineSpeakerCluster(id: id, embedding: [1, 0], segments: spans), decision: .anonymous)
    }

    /// Answers by the reference speech it's handed, so each speaker can be scripted.
    private final class ScriptedVerifier: VoiceVerifying, @unchecked Sendable {
        private let answer: @Sendable (OfflineSpeakerCluster.Span, [OfflineSpeakerCluster.Span]) -> VoiceVerdict
        private let lock = NSLock()
        private var count = 0
        init(_ answer: @escaping @Sendable (OfflineSpeakerCluster.Span, [OfflineSpeakerCluster.Span]) -> VoiceVerdict) {
            self.answer = answer
        }
        var calls: Int { lock.withLock { count } }
        func verdict(for region: OfflineSpeakerCluster.Span, reference: [OfflineSpeakerCluster.Span]) async -> VoiceVerdict {
            lock.withLock { count += 1 }
            return answer(region, reference)
        }
    }

    @Test("Evidence-backed speech outranks the diarizer's no-evidence default")
    func evidenceOutranksDefaultAssignment() {
        // Frames nobody voted on default to the first cluster (A). B actually
        // spoke for part of the entry.
        let speakers = [
            speaker("A", spans: [.init(start: 0, end: 20, quality: 1), .init(start: 20, end: 30, quality: 0)]),
            speaker("B", spans: [.init(start: 24, end: 26, quality: 0.8)]),
        ]
        let entries = [TranscriptEntry(source: .system, speaker: "Person 1", text: "Mm-hmm", timestamp: 23.5, end: 26)]
        #expect(SpeakerReattribution.reattributeEntries(entries, speakers: speakers).entries[0].speaker == "Person 2")
    }

    @Test("The most overlapping evidence wins, and a zero-length entry needs a covering span")
    func evidenceSpeakerOverlap() {
        let labeled = SpeakerReattribution.labelSpeakers([
            speaker("A", spans: [.init(start: 0, end: 11)]),
            speaker("B", spans: [.init(start: 11, end: 20)]),
            speaker("C", spans: [.init(start: 30, end: 40, quality: 0)]),
        ])
        let straddling = TranscriptEntry(source: .system, speaker: "x", text: "", timestamp: 10, end: 14)
        #expect(SpeakerReattribution.evidenceSpeaker(for: straddling, among: labeled)?.clusterID == "B")
        let instant = TranscriptEntry(source: .system, speaker: "x", text: "", timestamp: 5)
        #expect(SpeakerReattribution.evidenceSpeaker(for: instant, among: labeled)?.clusterID == "A")
        let noEvidence = TranscriptEntry(source: .system, speaker: "x", text: "", timestamp: 32, end: 35)
        #expect(SpeakerReattribution.evidenceSpeaker(for: noEvidence, among: labeled) == nil)
    }

    @Test("Entries with evidence never spend a voice check")
    func evidenceSkipsVerification() async {
        let verifier = ScriptedVerifier { _, _ in .different }
        let entries = [TranscriptEntry(source: .system, speaker: "Person 1", text: "Covered", timestamp: 2, end: 4)]
        let result = await SpeakerReattribution.reattributeEntries(
            entries, speakers: [speaker("A", spans: [.init(start: 0, end: 10)])], verifier: verifier
        )
        #expect(result.entries[0].speaker == "Person 1")
        #expect(verifier.calls == 0)
    }

    @Test("A backchannel the diarizer missed goes to the one speaker whose voice it matches")
    func verifiedBackchannelJoinsItsSpeaker() async {
        // Both speakers are 2s away, so proximity alone would pick A.
        let speakers = [
            speaker("A", spans: [.init(start: 0, end: 30)]),
            speaker("B", spans: [.init(start: 34, end: 60)]),
        ]
        let verifier = ScriptedVerifier { _, reference in reference.first?.start == 34 ? .same : .different }
        let entries = [TranscriptEntry(source: .system, speaker: "Person 1", text: "Yeah", timestamp: 31.5, end: 32)]
        let result = await SpeakerReattribution.reattributeEntries(entries, speakers: speakers, verifier: verifier)
        #expect(result.entries[0].speaker == "Person 2")
        #expect(verifier.calls == 2)
    }

    @Test("A voice unlike every speaker is never folded into the nearest one")
    func distinctVoiceIsNotFolded() async {
        let entries = [
            TranscriptEntry(source: .system, speaker: "Person 1", text: "Covered", timestamp: 5, end: 8),
            TranscriptEntry(source: .system, speaker: "Person 1", text: "Newcomer", timestamp: 10.5, end: 11.5),
            TranscriptEntry(source: .mic, speaker: "Dylan", text: "Mic", timestamp: 10.5),
        ]
        let result = await SpeakerReattribution.reattributeEntries(
            entries, speakers: [speaker("A", spans: [.init(start: 0, end: 10)])], verifier: ScriptedVerifier { _, _ in .different }
        )
        #expect(result.entries.map(\.speaker) == ["Person 1", "Unknown speaker 1", "Dylan"])
        #expect(result.leftoverLabelsByOriginalLabel == ["Person 1": "Unknown speaker 1"])
    }

    @Test("Without a clear verdict, proximity decides as before")
    func undecidedFallsBackToProximity() async {
        let speakers = [speaker("A", spans: [.init(start: 0, end: 10)]), speaker("B", spans: [.init(start: 20, end: 30)])]
        let entries = [
            TranscriptEntry(source: .system, speaker: "Person 1", text: "Near A", timestamp: 11, end: 11.5),
            TranscriptEntry(source: .system, speaker: "Person 1", text: "Far from both", timestamp: 15, end: 15.5),
        ]
        // Two "same" verdicts are as ambiguous as none.
        let result = await SpeakerReattribution.reattributeEntries(entries, speakers: speakers, verifier: ScriptedVerifier { _, _ in .same })
        #expect(result.entries.map(\.speaker) == ["Person 1", "Unknown speaker 1"])
    }

    @Test("Voice checks stop at the budget and the rest use proximity")
    func verificationBudget() async {
        let verifier = ScriptedVerifier { _, _ in .different }
        let entries = (0..<3).map {
            TranscriptEntry(source: .system, speaker: "Person 1", text: "Late", timestamp: 11 + Double($0) * 0.2, end: 11.1 + Double($0) * 0.2)
        }
        let result = await SpeakerReattribution.reattributeEntries(
            entries, speakers: [speaker("A", spans: [.init(start: 0, end: 10)])], verifier: verifier, verificationBudget: 2
        )
        #expect(verifier.calls == 2)
        #expect(result.entries.map(\.speaker) == ["Unknown speaker 1", "Unknown speaker 1", "Person 1"])
    }

    @Test("With one remote voice, an inconclusive check keeps a far entry with it")
    func singleVoiceKeepsInconclusiveEntries() async {
        let entries = [
            TranscriptEntry(source: .system, speaker: "Person 1", text: "Far", timestamp: 40, end: 40.4),
            TranscriptEntry(source: .system, speaker: "Person 1", text: "Different", timestamp: 50, end: 51),
        ]
        let verifier = ScriptedVerifier { region, _ in region.start == 50 ? .different : .undecided }
        let result = await SpeakerReattribution.reattributeEntries(
            entries, speakers: [speaker("A", spans: [.init(start: 0, end: 10)])], verifier: verifier
        )
        #expect(result.entries.map(\.speaker) == ["Person 1", "Unknown speaker 1"])
    }
}
