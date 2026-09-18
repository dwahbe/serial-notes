@preconcurrency import AVFoundation
import FluidAudio
import Foundation

/// Whether a stretch of the recording is spoken by the same voice as a known
/// speaker.
enum VoiceVerdict: Sendable, Equatable {
    case same
    case different
    /// The check couldn't reach a verdict (no usable reference speech, no speech
    /// detected, or an error). Never read as either answer.
    case undecided
}

/// Decides same-voice / different-voice for short stretches of the system
/// recording. A seam so speaker resolution and re-attribution can be tested
/// with scripted verdicts.
protocol VoiceVerifying: Sendable {
    /// Is `region` spoken by the voice whose speech is `reference`?
    func verdict(for region: OfflineSpeakerCluster.Span, reference: [OfflineSpeakerCluster.Span]) async -> VoiceVerdict
}

/// Pure geometry and decision logic for the splice check, kept separate from
/// audio I/O so it can be pinned by unit tests.
///
/// The check builds a ~10 s buffer — reference speech, the region, more
/// reference speech — and runs the offline diarizer over it. Inside one
/// 10 s segmentation window the model tracks speakers frame by frame, so it can
/// place even a sub-second backchannel with the surrounding voice, which the
/// whole-recording pipeline cannot: it only embeds speech that fills about 2 s
/// of a window, and zero-evidence frames default to its first cluster.
/// Measured on real 1:1 recordings with injected brief third voices, this
/// signal attributed every backchannel correctly while keeping the injected
/// voices apart.
enum SpliceVerification {
    static let sampleRate = 16_000.0
    /// Reference speech on each side of the region.
    static let firstReferenceSeconds = 4.0
    static let secondReferenceSeconds = 2.5
    static let gapSeconds = 0.25
    /// Context kept around the region itself, and its cap.
    static let regionPaddingSeconds = 0.15
    static let maxRegionSeconds = 3.0
    /// Reference spans must be confident, long enough to anchor a voice, and
    /// clear of the region so the region can't vouch for itself.
    static let minReferenceQuality: Float = 0.9
    static let minReferenceSpanSeconds = 0.8
    static let referenceClearanceSeconds = 0.5

    typealias Span = OfflineSpeakerCluster.Span

    struct Layout: Equatable {
        let firstReference: ClosedRange<Double>
        let region: ClosedRange<Double>
        let secondReference: ClosedRange<Double>
    }

    struct DiarizedSegment: Equatable {
        let speakerID: String
        let start: Double
        let end: Double
        let quality: Float
    }

    /// The stretch of recording actually spliced for `region`.
    static func regionWindow(_ region: Span, recordingDuration: Double) -> Span {
        let start = max(0, region.start - regionPaddingSeconds)
        let end = min(recordingDuration, max(region.end, region.start + 0.3) + regionPaddingSeconds)
        return Span(start: start, end: min(end, start + maxRegionSeconds))
    }

    /// Two reference windows from the speaker's confident speech, nearest the
    /// region first, never touching it. Nil when there isn't enough.
    static func referenceWindows(near window: Span, from reference: [Span]) -> (Span, Span)? {
        let usable = reference
            .filter {
                $0.quality >= minReferenceQuality
                    && $0.duration >= minReferenceSpanSeconds
                    && ($0.end <= window.start - referenceClearanceSeconds || $0.start >= window.end + referenceClearanceSeconds)
            }
            .sorted { abs($0.start - window.start) < abs($1.start - window.start) }
        guard usable.count >= 2 else { return nil }
        let first = Span(start: usable[0].start, end: usable[0].start + min(usable[0].duration, firstReferenceSeconds), quality: usable[0].quality)
        let second = Span(start: usable[1].start, end: usable[1].start + min(usable[1].duration, secondReferenceSeconds), quality: usable[1].quality)
        return (first, second)
    }

    /// Where each part sits in the spliced buffer.
    static func layout(firstReferenceSeconds first: Double, regionSeconds region: Double, secondReferenceSeconds second: Double) -> Layout {
        let regionStart = first + gapSeconds
        let secondStart = regionStart + region + gapSeconds
        return Layout(
            firstReference: 0...first,
            region: regionStart...(regionStart + region),
            secondReference: secondStart...(secondStart + second)
        )
    }

    /// Read the diarizer's output over the spliced buffer. Both reference parts
    /// must land on one speaker with real evidence; the region is the same voice
    /// when its evidence-backed majority is that speaker, a different voice when
    /// it's another, and undecided when the model left it without evidence.
    static func verdict(segments: [DiarizedSegment], layout: Layout) -> VoiceVerdict {
        func majority(_ range: ClosedRange<Double>) -> String? {
            var votes: [String: Double] = [:]
            for segment in segments where segment.quality > 0 {
                let overlap = min(range.upperBound, segment.end) - max(range.lowerBound, segment.start)
                if overlap > 0 { votes[segment.speakerID, default: 0] += overlap }
            }
            return votes.max { $0.value < $1.value }?.key
        }
        guard let first = majority(layout.firstReference),
              let second = majority(layout.secondReference),
              first == second,
              let region = majority(layout.region) else { return .undecided }
        return region == first ? .same : .different
    }
}

/// Production verifier: reads the needed slices of `system.wav`, splices them,
/// and runs the offline diarizer (already loaded under `ModelComputePolicy`).
struct SpliceVoiceVerifier: VoiceVerifying {
    let recordingURL: URL
    let models: OfflineDiarizerModels

    func verdict(for region: OfflineSpeakerCluster.Span, reference: [OfflineSpeakerCluster.Span]) async -> VoiceVerdict {
        guard !Task.isCancelled, let duration = Self.duration(of: recordingURL) else { return .undecided }
        let window = SpliceVerification.regionWindow(region, recordingDuration: duration)
        guard window.duration > 0,
              let (firstRef, secondRef) = SpliceVerification.referenceWindows(near: window, from: reference),
              let first = Self.read(firstRef, from: recordingURL),
              let target = Self.read(window, from: recordingURL),
              let second = Self.read(secondRef, from: recordingURL),
              !first.isEmpty, !target.isEmpty, !second.isEmpty else { return .undecided }

        let rate = SpliceVerification.sampleRate
        let gap = [Float](repeating: 0, count: Int(SpliceVerification.gapSeconds * rate))
        let buffer = first + gap + target + gap + second
        let layout = SpliceVerification.layout(
            firstReferenceSeconds: Double(first.count) / rate,
            regionSeconds: Double(target.count) / rate,
            secondReferenceSeconds: Double(second.count) / rate
        )
        guard let segments = try? await Self.diarize(buffer, models: models) else { return .undecided }
        return SpliceVerification.verdict(segments: segments, layout: layout)
    }

    /// Runs one short diarization. The non-Sendable manager never escapes this call.
    private nonisolated static func diarize(_ samples: [Float], models: OfflineDiarizerModels) async throws -> [SpliceVerification.DiarizedSegment] {
        try Task.checkCancellation()
        var config = OfflineDiarizerConfig.default
        config.embedding.minSegmentDurationSeconds = 0
        let manager = OfflineDiarizerManager(config: config)
        manager.initialize(models: models)
        return try await manager.process(audio: samples).segments.map {
            .init(speakerID: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds), quality: $0.qualityScore)
        }
    }

    private static func duration(of url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    /// `span` of the recording, mono, resampled to 16 kHz by the same converter
    /// the diarizer uses on the whole recording.
    static func read(_ span: OfflineSpeakerCluster.Span, from url: URL) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let source = file.processingFormat
        let startFrame = AVAudioFramePosition(span.start * source.sampleRate)
        let frameCount = AVAudioFrameCount(max(0, (span.end - span.start) * source.sampleRate))
        guard frameCount > 0, startFrame < file.length,
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frameCount) else { return nil }
        file.framePosition = startFrame
        guard (try? file.read(into: input, frameCount: frameCount)) != nil, input.frameLength > 0 else { return nil }
        return try? AudioConverter(sampleRate: SpliceVerification.sampleRate).resampleBuffer(input)
    }
}
