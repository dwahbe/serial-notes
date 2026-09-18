import Foundation
import Testing

@testable import SerialNotes

@Suite("Splice voice verification")
struct VoiceVerificationTests {
    private typealias Span = OfflineSpeakerCluster.Span

    @Test("The spliced region is padded, clamped to the recording, and capped")
    func regionWindow() {
        let padded = SpliceVerification.regionWindow(Span(start: 10, end: 11), recordingDuration: 100)
        #expect(abs(padded.start - 9.85) < 1e-9 && abs(padded.end - 11.15) < 1e-9)

        let atStart = SpliceVerification.regionWindow(Span(start: 0.05, end: 1), recordingDuration: 100)
        #expect(atStart.start == 0)

        let atEnd = SpliceVerification.regionWindow(Span(start: 99.5, end: 100), recordingDuration: 100)
        #expect(atEnd.end == 100)

        // A zero-length entry still gets enough audio to hear.
        let instant = SpliceVerification.regionWindow(Span(start: 50, end: 50), recordingDuration: 100)
        #expect(abs(instant.duration - 0.6) < 1e-9)

        let long = SpliceVerification.regionWindow(Span(start: 10, end: 20), recordingDuration: 100)
        #expect(abs(long.duration - SpliceVerification.maxRegionSeconds) < 1e-9)
    }

    @Test("References are confident, long enough, clear of the region, and nearest first")
    func referenceWindows() {
        let window = Span(start: 100, end: 101)
        let reference = [
            Span(start: 20, end: 30),                   // usable, far
            Span(start: 95, end: 99.4),                 // usable, nearest
            Span(start: 101.2, end: 104),               // inside the clearance
            Span(start: 102, end: 102.5),               // too short
            Span(start: 110, end: 118, quality: 0.5),   // not confident
            Span(start: 60, end: 61),                   // usable, second nearest
        ]
        let windows = SpliceVerification.referenceWindows(near: window, from: reference)
        #expect(windows?.0 == Span(start: 95, end: 99))           // truncated to 4s
        #expect(windows?.1 == Span(start: 60, end: 61))
        #expect(SpliceVerification.referenceWindows(near: window, from: [Span(start: 20, end: 30)]) == nil)
    }

    @Test("Layout places the region between the references with gaps")
    func layoutOffsets() {
        let layout = SpliceVerification.layout(firstReferenceSeconds: 4, regionSeconds: 1, secondReferenceSeconds: 2.5)
        #expect(layout.firstReference == 0...4)
        #expect(layout.region == 4.25...5.25)
        #expect(layout.secondReference == 5.5...8)
    }

    private let standard = SpliceVerification.layout(firstReferenceSeconds: 4, regionSeconds: 1, secondReferenceSeconds: 2.5)

    private func segment(_ id: String, _ start: Double, _ end: Double, quality: Float = 1) -> SpliceVerification.DiarizedSegment {
        .init(speakerID: id, start: start, end: end, quality: quality)
    }

    @Test("Same voice when the region's evidence lands on the reference speaker")
    func sameVerdict() {
        #expect(SpliceVerification.verdict(segments: [segment("0", 0, 8)], layout: standard) == .same)
    }

    @Test("Different voice when the region's evidence lands on another speaker")
    func differentVerdict() {
        let segments = [segment("0", 0, 4.3), segment("1", 4.3, 5.2), segment("0", 5.4, 8)]
        #expect(SpliceVerification.verdict(segments: segments, layout: standard) == .different)
    }

    @Test("No verdict when the references disagree or the region has no evidence")
    func undecidedVerdicts() {
        let split = [segment("0", 0, 4), segment("0", 4.25, 5.25), segment("1", 5.5, 8)]
        #expect(SpliceVerification.verdict(segments: split, layout: standard) == .undecided)

        let noEvidence = [segment("0", 0, 4), segment("1", 4.25, 5.25, quality: 0), segment("0", 5.5, 8)]
        #expect(SpliceVerification.verdict(segments: noEvidence, layout: standard) == .undecided)

        let missingReference = [segment("0", 4.25, 8)]
        #expect(SpliceVerification.verdict(segments: missingReference, layout: standard) == .undecided)
    }
}
