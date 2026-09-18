import AVFoundation
import Foundation
import Testing
import os

@testable import SerialNotes

/// Replays saved recordings through the production transcription pipeline —
/// the same `TranscriptionService` calls `RecordingState` makes, with the saved
/// `mic.wav` / `system.wav` standing in for live capture — so changes to
/// transcription, speaker identity, and summaries can be measured on real
/// meetings instead of argued about.
///
/// Manual, never CI: gated behind `SERIAL_REPLAY=1`.
///
/// - `SERIAL_REPLAY_MANIFEST`: JSON `{ "sessions": [{ "path": "...", "name": "..." }] }`.
///   `path` is a session directory holding `mic.wav` + `system.wav` (and
///   optionally `session.json`). `name` names the output folder.
/// - `SERIAL_REPLAY_OUT`: output root. Each session gets `<out>/<name>/` with the
///   replayed `transcript.md` and a `replay.json` timing report.
/// - `SERIAL_REPLAY_ONLY`: optional session `name` to run just one entry.
///
/// **Source directories are never written to.** The WAVs are symlinked into the
/// output folder, which is refused if it resolves inside a source directory.
/// Speaker clip extraction is off, so nothing lands in app support either; the
/// offline identity pass and re-attribution still run, and their result is the
/// speaker labels in the replayed transcript.
@Suite("Meeting replay (manual)", .serialized)
struct MeetingReplayTests {

    struct Manifest: Decodable {
        struct Session: Decodable {
            let path: String
            let name: String
            var micName: String?
        }
        let sessions: [Session]
    }

    private struct SessionTiming: Decodable {
        let startedAt: String?
        let endedAt: String?
        let summaryCutoffSeconds: Double?
    }

    private struct Report: Encodable {
        let name: String
        let source: String
        let audioSeconds: [String: Double]
        let feedSeconds: Double
        let finalizeSeconds: Double
        let phases: [PhaseMark]
        let pendingSpeakerCount: Int
        let summaryCutoffSeconds: Double?
        let speakerCandidates: [String]
        let summary: SummaryDiagnostics?
    }

    private struct PhaseMark: Encodable, Sendable {
        let phase: String
        let atSeconds: Double
    }

    private static func seconds(since start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: .now)
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    @Test("Replay saved sessions through the production pipeline")
    func replaySessions() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SERIAL_REPLAY"] == "1",
              let manifestPath = env["SERIAL_REPLAY_MANIFEST"],
              let outPath = env["SERIAL_REPLAY_OUT"] else { return }

        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: URL(fileURLWithPath: manifestPath)))
        let outRoot = URL(fileURLWithPath: outPath, isDirectory: true).standardizedFileURL
        let only = env["SERIAL_REPLAY_ONLY"]

        // The live transcript's punctuation never reaches the final render, so
        // the deterministic heuristic keeps the replay fast and keeps hundreds
        // of streaming rewrites off the on-device model.
        TranscriptRewriterFactory.overrideForTesting.withLock { $0 = { HeuristicRewriter() } }
        defer { TranscriptRewriterFactory.overrideForTesting.withLock { $0 = nil } }

        for entry in manifest.sessions where only == nil || only == entry.name {
            try await replay(entry, outRoot: outRoot)
        }
    }

    private func replay(_ entry: Manifest.Session, outRoot: URL) async throws {
        let fm = FileManager.default
        let source = URL(fileURLWithPath: entry.path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let outDir = outRoot.appendingPathComponent(entry.name, isDirectory: true).standardizedFileURL

        // Never write into the recording being replayed.
        let sourcePrefix = source.path.hasSuffix("/") ? source.path : source.path + "/"
        guard !outDir.path.hasPrefix(sourcePrefix), outDir.path != source.path else {
            Issue.record("output \(outDir.path) is inside source \(source.path)")
            return
        }

        if fm.fileExists(atPath: outDir.path) {
            try fm.removeItem(at: outDir)
        }
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        for name in ["mic.wav", "system.wav"] {
            let target = source.appendingPathComponent(name)
            guard fm.fileExists(atPath: target.path) else { continue }
            try fm.createSymbolicLink(at: outDir.appendingPathComponent(name), withDestinationURL: target)
        }

        let micName = entry.micName ?? "Dylan"
        let timing = (try? JSONDecoder().decode(SessionTiming.self, from: Data(contentsOf: source.appendingPathComponent("session.json"))))
        let iso = ISO8601DateFormatter()
        let sessionStart = timing?.startedAt.flatMap { iso.date(from: $0) } ?? Date()

        let (enrollments, candidates) = await MainActor.run { () -> ([EnrollmentClip], [SpeakerIdentityMatcher.Candidate]) in
            let store = VoiceProfileStore()
            var clips: [EnrollmentClip] = []
            if let you = store.yourProfile, let clip = store.loadClipSamples(for: you) {
                clips.append(EnrollmentClip(name: micName, side: .mic, samples: clip.samples, sampleRate: clip.sampleRate))
            }
            // Cached embeddings only: a replay must never write into the store.
            let candidates = store.otherProfiles.compactMap { profile -> SpeakerIdentityMatcher.Candidate? in
                guard let embedding = store.embedding(for: profile) else { return nil }
                return .init(profileID: profile.id, name: profile.name, embedding: embedding)
            }
            return (clips, candidates)
        }

        let service = TranscriptionService()
        try await service.downloadModelsIfNeeded()
        let settings = SummarySettings.Snapshot(generateSummary: true, generateActionItems: true)
        try await service.startSession(
            sessionDirectory: outDir,
            sessionStart: sessionStart,
            enrollments: enrollments,
            summarySettings: settings,
            micPrimaryName: micName
        )

        // Feed both sides in 100 ms buffers, interleaved so the two timelines
        // advance together the way live capture delivers them.
        let micFile = try? AVAudioFile(forReading: outDir.appendingPathComponent("mic.wav"))
        let systemFile = try? AVAudioFile(forReading: outDir.appendingPathComponent("system.wav"))
        var audioSeconds: [String: Double] = [:]
        if let micFile { audioSeconds["mic"] = Double(micFile.length) / micFile.processingFormat.sampleRate }
        if let systemFile { audioSeconds["system"] = Double(systemFile.length) / systemFile.processingFormat.sampleRate }

        func nextBuffer(_ file: AVAudioFile?) -> AVAudioPCMBuffer? {
            guard let file, file.framePosition < file.length else { return nil }
            let frames = AVAudioFrameCount(max(1, Int(file.processingFormat.sampleRate / 10)))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else { return nil }
            do { try file.read(into: buffer, frameCount: frames) } catch { return nil }
            return buffer.frameLength > 0 ? buffer : nil
        }

        let feedStart = ContinuousClock.now
        while true {
            let mic = nextBuffer(micFile)
            let system = nextBuffer(systemFile)
            if mic == nil, system == nil { break }
            if let mic { await service.processMicAudio(CapturedAudioBuffer(buffer: mic)) }
            if let system { await service.processSystemAudio(CapturedAudioBuffer(buffer: system)) }
        }
        let feedSeconds = Self.seconds(since: feedStart)

        let phases = OSAllocatedUnfairLock(initialState: [PhaseMark]())
        let finalizeStart = ContinuousClock.now
        let longest = audioSeconds.values.max() ?? 0
        let result = await service.endSession(
            summarySettings: settings,
            keepAudioFiles: true,
            sessionEnd: sessionStart.addingTimeInterval(longest),
            summaryCutoff: timing?.summaryCutoffSeconds,
            streamingCoverage: [.mic: .complete, .system: .complete],
            manualNotesMarkdown: nil,
            extractSpeakers: false,
            performOfflineIdentity: true,
            speakerCandidates: candidates,
            offlineIdentifier: OfflineSpeakerIdentifier(),
            offlineIdentityTimeout: nil,
            requirePreparedOfflineModels: false,
            onPhase: { phase in
                let mark = PhaseMark(phase: String(describing: phase), atSeconds: Self.seconds(since: finalizeStart))
                phases.withLock { $0.append(mark) }
            }
        )
        let finalizeSeconds = Self.seconds(since: finalizeStart)

        let report = Report(
            name: entry.name,
            source: source.path,
            audioSeconds: audioSeconds,
            feedSeconds: feedSeconds,
            finalizeSeconds: finalizeSeconds,
            phases: phases.withLock { $0 },
            pendingSpeakerCount: result.pendingSpeakerCount,
            summaryCutoffSeconds: timing?.summaryCutoffSeconds,
            speakerCandidates: candidates.map(\.name),
            summary: result.summaryDiagnostics
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: outDir.appendingPathComponent("replay.json"))
        print(String(format: "[replay] %@: audio %.0fs, feed %.1fs, finalize %.1fs",
                     entry.name, longest, feedSeconds, finalizeSeconds))
        #expect(fm.fileExists(atPath: outDir.appendingPathComponent("transcript.md").path))
    }
}
