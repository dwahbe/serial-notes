@preconcurrency import AVFoundation
import FluidAudio
import Foundation

struct FinalizedSessionResult: Sendable {
    let pendingSpeakerCount: Int
    let manualNotesCommitted: Bool
    /// How the summary and action items were produced, for `session.json`.
    var summaryDiagnostics: SummaryDiagnostics? = nil
}

/// The exact `TranscriptionService` surface `RecordingState` drives, as a seam
/// for lifecycle tests. `TranscriptionService` is the production conformer.
protocol TranscriptionSessionManaging: Actor {
    func downloadModelsIfNeeded() async throws
    func setCallbacks(onError: (@Sendable (Error) -> Void)?)
    func startSession(
        sessionDirectory: URL,
        sessionStart: Date,
        enrollments: [EnrollmentClip],
        summarySettings: SummarySettings.Snapshot,
        micPrimaryName: String
    ) async throws
    func endSession(
        summarySettings: SummarySettings.Snapshot,
        keepAudioFiles: Bool,
        sessionEnd: Date?,
        summaryCutoff: TimeInterval?,
        streamingCoverage: [AudioSide: StreamingCoverage],
        manualNotesMarkdown: String?,
        extractSpeakers: Bool,
        performOfflineIdentity: Bool,
        speakerCandidates: [SpeakerIdentityMatcher.Candidate],
        offlineIdentifier: OfflineSpeakerIdentifier?,
        offlineIdentityTimeout: Duration?,
        requirePreparedOfflineModels: Bool,
        onPhase: (@Sendable (FinalizationPhase) -> Void)?
    ) async -> FinalizedSessionResult
    func processMicAudio(_ captured: CapturedAudioBuffer) async
    func processSystemAudio(_ captured: CapturedAudioBuffer) async
}

actor TranscriptionService: TranscriptionSessionManaging {
    // MARK: - Callbacks (set by RecordingState)

    /// Called when a transcription error occurs. Delivered off-main; caller hops to main if needed.
    var onError: (@Sendable (Error) -> Void)?

    func setCallbacks(onError: (@Sendable (Error) -> Void)?) {
        self.onError = onError
    }

    // MARK: - FluidAudio components

    private var sideStates: [AudioSide: SideState] = [
        .mic: SideState(),
        .system: SideState()
    ]

    // MARK: - Session state

    private var transcriptHandle: FileHandle?
    private var sessionStart: Date?
    private var sessionDate: Date?
    private var sessionDirectory: URL?
    private var rewriter: (any TranscriptRewriter)?
    /// Constructed at session start when the user has summary or action items
    /// enabled, so the underlying LanguageModelSessions can prewarm during the
    /// recording instead of paying ~200–500ms cold-start each at session end.
    /// Falls through to lazy construction in `spliceTopSections` if the
    /// user toggled summary on after recording started.
    private var summarizer: (any TranscriptSummarizer)?
    /// Set by `spliceTopSections` for the session being finalized; cleared at the
    /// start of every `endSession` so one meeting's diagnostics can't reach another.
    private var lastSummaryDiagnostics: SummaryDiagnostics?
    private var activeSessionID: UUID?
    private var activeRewriteTaskCount = 0
    /// Timestamps of utterances whose rewrite is still in flight. `flushOldEntries`
    /// will not advance past the minimum value here, so a slow rewrite for an
    /// older utterance can still land in `pendingEntries` before its slot flushes.
    private var inflightRewriteTimestamps: [TimeInterval] = []
    private var rewriteDrainContinuations: [CheckedContinuation<Void, Never>] = []
    /// Handles for in-flight rewrite tasks. Drained on session end so a wedged
    /// Foundation Models call can't keep running into the next session.
    private var rewriteTasks: [Task<Void, Never>] = []
    private static let rewriteDrainTimeout: Duration = .seconds(5)
    private static let leftoverSpeakerIndexOffset = 10_000
    private var cachedFinalAsrModels: AsrModels?
    private var finalAsrModelsTask: Task<AsrModels, Error>?

    private var pendingEntries: [TranscriptEntry] = []
    /// The exact entries that survived the streaming/final-ASR pipeline. Retained only
    /// through finalization so offline re-attribution never has to recover timing and
    /// channel ownership from the lossy Markdown rendering.
    private var finalTranscriptEntries: [TranscriptEntry] = []
    /// Names enrolled on the mic side this session. Preserved when the final render
    /// collapses the mic channel to a single primary speaker during remote calls.
    private var enrolledMicNames: Set<String> = []
    /// The label for the user's own (mic) voice — their preferred name, or "You"
    /// when unset. Drives the streaming default mic label and the final-render
    /// collapse target. Set at session start, reset to "You" on session end.
    private var micPrimaryName = "You"
    private var streamingEchoContext = EchoSuppressionContext()
    private var streamingEntryCount = 0
    private var streamingEntrySources = Set<AudioSide>()
    private var lastFlushedTimestamp: TimeInterval = 0
    /// How much of each side's captured audio actually reached the streaming
    /// pipeline, reported by the session's `AudioFeedPipeline` at stop. Anything
    /// past a side's coverage is absent from the streaming transcript *and* its
    /// diarizer timeline, so the final render must neither fall back to the
    /// streaming transcript as if complete nor attribute beyond coverage.
    /// Set at `endSession` entry; empty (= assume complete) otherwise.
    private var streamingCoverage: [AudioSide: StreamingCoverage] = [:]
    private static let flushDelaySeconds: TimeInterval = 3.0
    private static let echoSuppressionLookbackSeconds: TimeInterval = 30 * 60
    private static let maxEchoSuppressionSystemEntries = 64
    // Final-render cross-channel echo filter (see CrossChannelEchoFilter). Window
    // is generous because echo can finalize tens of seconds after its source when
    // the two channels' EOU segmentation drifts; the dominance guard keeps it safe.
    private static let echoFilterWindowSeconds: TimeInterval = 45
    // Verbatim echo lands near 1.0 containment; coincidental shared filler ("sounds
    // good", "i think so") lands around 0.5. Keep the threshold above that filler
    // band, and never judge utterances shorter than 4 words — too little signal to
    // tell a real short turn from an echo, so dropping them loses genuine speech.
    private static let echoFilterContainmentThreshold = 0.7
    private static let echoFilterMinWords = 4
    private static let minimumFinalAudioDuration: TimeInterval = 1.0
    private static let diarizerProcessInterval: TimeInterval = 0.75
    private static let streamingErrorReportThreshold = 5

    private var modelsLoaded = false
    /// Gate on the streaming ingest path: buffers are accepted only between
    /// `startSession` and the *first statement* of `endSession`. This is what
    /// makes a hard drain timeout safe — a straggler consumer's late send lands
    /// here and is dropped instead of polluting the finalizing (or next)
    /// session's per-side state.
    private var acceptingStreamingAudio = false

    /// Test hook for the ingest gate.
    var isAcceptingStreamingAudio: Bool { acceptingStreamingAudio }

    // MARK: - Model Lifecycle

    /// The one home of the diarizer variant — both channels must share it, and
    /// a different variant silently shifts diarization accuracy (pinned to what
    /// 0.13.6's parameterless initialize() loaded implicitly; tests pin it too).
    static let diarizerVariant: LSEENDVariant = .dihard3

    /// The production streaming-ASR construction path — tests pin its compute
    /// units, so route any new manager creation through here.
    static func makeStreamingAsrManager() -> StreamingEouAsrManager {
        StreamingEouAsrManager(configuration: ModelComputePolicy.configuration())
    }

    func downloadModelsIfNeeded() async throws {
        guard !modelsLoaded else {
            prefetchFinalAsrModelsIfNeeded()
            return
        }

        let micManager = Self.makeStreamingAsrManager()
        let sysManager = Self.makeStreamingAsrManager()
        try await micManager.loadModels()
        try await sysManager.loadModels()

        // Explicit .cpuOnly (also FluidAudio's default, and its documented
        // fastest units for LS-EEND) so no load site inherits a GPU-capable
        // default — see ModelComputePolicy.
        let sysDia = LSEENDDiarizer()
        try await sysDia.initialize(variant: Self.diarizerVariant, computeUnits: .cpuOnly)
        let micDia = LSEENDDiarizer()
        try await micDia.initialize(variant: Self.diarizerVariant, computeUnits: .cpuOnly)

        sideStates[.mic]?.asr = micManager
        sideStates[.system]?.asr = sysManager
        sideStates[.mic]?.diarizer = micDia
        sideStates[.system]?.diarizer = sysDia
        modelsLoaded = true
        prefetchFinalAsrModelsIfNeeded()
    }

    // MARK: - Session Lifecycle

    func startSession(
        sessionDirectory: URL,
        sessionStart: Date,
        enrollments: [EnrollmentClip] = [],
        summarySettings: SummarySettings.Snapshot = .disabled,
        micPrimaryName: String = "You"
    ) async throws {
        guard modelsLoaded else {
            throw TranscriptionError.modelsNotLoaded
        }
        self.micPrimaryName = micPrimaryName

        for side in AudioSide.allCases {
            await sideStates[side]?.asr?.reset()
            sideStates[side]?.diarizer?.reset()
            sideStates[side]?.resetSession()
        }
        activeSessionID = UUID()
        activeRewriteTaskCount = 0
        inflightRewriteTimestamps.removeAll()
        rewriteTasks.removeAll()
        resumeRewriteDrainContinuations()

        // Prime diarizers with saved voice profiles so known speakers get named.
        enrolledMicNames = []
        for clip in enrollments {
            if clip.side == .mic { enrolledMicNames.insert(clip.name) }
            let diarizer = sideStates[clip.side]?.diarizer
            do {
                _ = try diarizer?.enrollSpeaker(
                    withAudio: clip.samples,
                    sourceSampleRate: clip.sampleRate,
                    named: clip.name
                )
            } catch {
                // Priming is best-effort — a bad clip shouldn't block the session.
                onError?(error)
            }
        }

        self.sessionStart = sessionStart
        self.sessionDate = sessionStart
        self.sessionDirectory = sessionDirectory
        pendingEntries = []
        finalTranscriptEntries = []
        streamingEchoContext.reset()
        streamingEntryCount = 0
        streamingEntrySources = []
        streamingCoverage = [:]
        lastFlushedTimestamp = 0

        // The EOU callbacks installed below dispatch into `handleUtterance`,
        // which reads `self.rewriter`. Assign the rewriter (and any prewarm)
        // before installing the callbacks so the first utterance can never see
        // a nil rewriter — a future reorder would silently regress to heuristic
        // punctuation on session start.
        let newRewriter = TranscriptRewriterFactory.make()
        rewriter = newRewriter
        if let fm = newRewriter as? FoundationModelsRewriter {
            Task.detached { await fm.prewarm() }
        }

        // Prewarm summarizer in parallel — the real call lands at session end,
        // but loading the LanguageModelSessions during recording hides
        // ~200–500ms of cold-start each from the user-visible "Generating
        // summary…" wait.
        if summarySettings.generateSummary || summarySettings.generateActionItems,
           let newSummarizer = TranscriptSummarizerFactory.make() {
            summarizer = newSummarizer
            Task.detached { await newSummarizer.prewarm() }
        } else {
            summarizer = nil
        }

        let transcriptURL = sessionDirectory.appendingPathComponent("transcript.md")
        FileManager.default.createFile(atPath: transcriptURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: transcriptURL)
        transcriptHandle = handle

        // Write placeholder header with duration=0. endSession replaces it with the
        // final duration when it regenerates the whole transcript and writes it atomically.
        let header = TranscriptFormatter.header(date: sessionStart, duration: 0)
        handle.write(Data(header.utf8))

        // ASR callbacks (rewriter must already be assigned — see comment above).
        let micAsr = sideStates[.mic]?.asr
        let systemAsr = sideStates[.system]?.asr
        await micAsr?.setEouCallback { [weak self] text in
            guard let self else { return }
            Task { await self.handleUtterance(text, source: .mic) }
        }
        await systemAsr?.setEouCallback { [weak self] text in
            guard let self else { return }
            Task { await self.handleUtterance(text, source: .system) }
        }

        // Open the ingest gate LAST: everything above can throw, and a session
        // that failed to start must not leave the gate open (nothing may feed
        // audio outside a successfully-started session).
        acceptingStreamingAudio = true
    }

    /// Returns the number of unrecognized system-side speakers for which an
    /// enrollment clip + `speakers.json` entry was written (0 when none / not
    /// applicable). The caller uses it to decide whether to offer post-meeting naming.
    @discardableResult
    func endSession(
        summarySettings: SummarySettings.Snapshot = .disabled,
        keepAudioFiles: Bool = true,
        sessionEnd: Date? = nil,
        summaryCutoff: TimeInterval? = nil,
        streamingCoverage: [AudioSide: StreamingCoverage] = [:],
        manualNotesMarkdown: String? = nil,
        extractSpeakers: Bool = true,
        performOfflineIdentity: Bool = true,
        speakerCandidates: [SpeakerIdentityMatcher.Candidate] = [],
        offlineIdentifier: OfflineSpeakerIdentifier? = nil,
        offlineIdentityTimeout: Duration? = nil,
        requirePreparedOfflineModels: Bool = false,
        onPhase: (@Sendable (FinalizationPhase) -> Void)? = nil
    ) async -> FinalizedSessionResult {
        // Close the ingest gate before anything else — from here on a straggler
        // buffer (e.g. from a drain-timeout abandoned consumer) must be dropped,
        // not fed into state that is being finalized.
        acceptingStreamingAudio = false
        lastSummaryDiagnostics = nil
        self.streamingCoverage = streamingCoverage
        onPhase?(.finishingTranscript)
        for side in AudioSide.allCases {
            do {
                if let text = try await sideStates[side]?.asr?.finish() {
                    enqueueFinalUtterance(text, source: side)
                }
            } catch {
                await handleStreamingASRError(error, source: side, stage: "finish")
            }
        }

        await drainRewriteTasks()
        for side in AudioSide.allCases {
            _ = try? sideStates[side]?.diarizer?.process()
            _ = try? sideStates[side]?.diarizer?.finalizeSession()
        }

        flushAllEntries()

        // Finalization can run long after the recording actually stopped (a new
        // recording may already be capturing), so the duration comes from the
        // stop-press timestamp the caller snapshotted, not from "now".
        let duration = sessionStart.map { (sessionEnd ?? Date()).timeIntervalSince($0) } ?? 0
        let finalHeader = TranscriptFormatter.header(date: sessionDate ?? sessionStart ?? Date(), duration: duration)

        onPhase?(.improvingTranscript)
        let highAccuracyResult = await highAccuracyTranscript(
            header: finalHeader,
            mergeBoundary: summaryCutoff
        )

        // "Interrupted" is a session-level fact: content sourced from the
        // streaming pipeline (a merged side on the high-accuracy path, or
        // everything on the fallback path) is missing its tail. EVERY write
        // path below — including the offline identity pass's re-render — must
        // carry the note, or a truncated transcript ships looking complete.
        let interruptionNote: String? = Self.interruptionNoteApplies(
            mergedStreamingSides: highAccuracyResult?.mergedStreamingSides ?? [],
            usedFallbackStreamingRender: highAccuracyResult == nil,
            coverage: streamingCoverage
        ) ? Self.truncatedTranscriptNote : nil
        if interruptionNote != nil {
            NSLog("[SerialNotes/Transcription] streaming coverage incomplete — transcript marked as interrupted")
        }

        var pendingTranscriptWrite: String?
        if let highAccuracyResult {
            try? transcriptHandle?.close()
            transcriptHandle = nil
            finalTranscriptEntries = highAccuracyResult.render.entries
            pendingTranscriptWrite = highAccuracyResult.render.text
        } else {
            // Final ASR unavailable — re-render the streaming entries instead of
            // keeping the raw per-EOU file with a patched header. The entry array
            // is populated behind the exact guards that wrote the streaming file
            // (flush floor + echo suppression), so content is identical; the
            // render adds the final header and the same turn merging every other
            // path gets. Streaming timestamps are EOU-window midpoints, so gap
            // measurement here is approximate — acceptable next to shipping the
            // fragmentation the merge exists to fix.
            try? transcriptHandle?.close()
            pendingTranscriptWrite = renderEntries(
                header: finalHeader,
                entries: finalTranscriptEntries,
                mergeBoundary: summaryCutoff
            )
        }
        transcriptHandle = nil

        // Both paths leave a finalized transcript on disk — splice manual notes,
        // summary, and action items between the header and the first entry when
        // requested.
        var pendingSpeakerCount = 0
        var manualNotesCommitted = false
        if let directory = sessionDirectory {
            // Offline identity pass: re-diarize the system audio, re-attribute the
            // transcript's "Person N" labels to the speakers it actually finds, and
            // build the speaker sidecar. Runs BEFORE the summary (so the summary sees
            // the corrected labels) and before audio cleanup (it reads system.wav).
            // Returns nil if it couldn't run (no system audio / models unavailable),
            // in which case we fall back to the streaming-diarizer extraction below.
            var offlinePassRan = false
            if performOfflineIdentity, let offlineIdentifier {
                onPhase?(.identifyingSpeakers)
                if let count = await runOfflineIdentityPass(
                    directory: directory,
                    identifier: offlineIdentifier,
                    candidates: speakerCandidates,
                    header: finalHeader,
                    transcriptEntries: finalTranscriptEntries,
                    extractSpeakerClips: extractSpeakers,
                    timeout: offlineIdentityTimeout,
                    requirePreparedModels: requirePreparedOfflineModels,
                    mergeBoundary: summaryCutoff,
                    trailingNote: interruptionNote
                ) {
                    pendingSpeakerCount = count
                    offlinePassRan = true
                    pendingTranscriptWrite = nil
                }
            }

            // If the offline pass did not write a re-attributed render, put the
            // high-accuracy or re-rendered streaming transcript on disk now. This
            // avoids redundant writes on the successful offline path while keeping
            // the summary/fallback steps' "read transcript.md" contract intact.
            if let pendingTranscriptWrite {
                writeTranscript(pendingTranscriptWrite, in: directory, trailingNote: interruptionNote)
            }

            // Only announce the summary stage when the splice will actually run a
            // model call — otherwise the bar would dwell on a no-op.
            if summarySettings.generateSummary || summarySettings.generateActionItems {
                onPhase?(.summarizing)
            }
            manualNotesCommitted = await spliceTopSections(
                sessionDirectory: directory,
                header: finalHeader,
                settings: summarySettings,
                summaryCutoff: summaryCutoff,
                manualNotesMarkdown: manualNotesMarkdown
            )
            onPhase?(.wrappingUp)
            // Streaming-diarizer fallback — only for normal stops when the offline
            // pass didn't run (no system audio, unavailable models, or timeout).
            // App quit keeps clip extraction off, so it skips this path too.
            // Anchored on the exact per-fragment entries, NOT the on-disk render:
            // rendered blocks are turn-merged, so re-parsing the file would leave
            // one timestamp per block and `segmentsCovering`'s ±1.5s tolerance
            // would drop most of a speaker's diarizer segments.
            if extractSpeakers, !offlinePassRan {
                pendingSpeakerCount = extractUnnamedSystemSpeakers(
                    in: directory,
                    transcriptEntries: finalTranscriptEntries
                )
            }
            if !keepAudioFiles {
                // Must run after high-accuracy ASR, the offline pass, summary splice, and
                // clip extraction — all read the raw audio.
                deleteAudioFiles(in: directory)
            }
        }

        sessionStart = nil
        sessionDate = nil
        sessionDirectory = nil
        rewriter = nil
        summarizer = nil
        activeSessionID = nil
        enrolledMicNames = []
        micPrimaryName = "You"
        finalTranscriptEntries = []
        // A buffer that slipped past the gate before endSession closed it (it
        // was suspended inside asr.process) can enqueue a late entry after the
        // flush — clear it here so it can't linger between sessions.
        pendingEntries = []
        self.streamingCoverage = [:]
        return FinalizedSessionResult(
            pendingSpeakerCount: pendingSpeakerCount,
            manualNotesCommitted: manualNotesCommitted,
            summaryDiagnostics: lastSummaryDiagnostics
        )
    }

    // MARK: - Offline identity pass

    /// Re-diarize the saved system audio into final speakers, re-attribute the
    /// transcript's labels to them, and write the speaker sidecar. Returns the number
    /// of speakers offered for naming (suggested + anonymous), or nil if the pass
    /// couldn't run (no system audio / models unavailable) so the caller can fall back.
    private func runOfflineIdentityPass(
        directory: URL,
        identifier: OfflineSpeakerIdentifier,
        candidates: [SpeakerIdentityMatcher.Candidate],
        header: String,
        transcriptEntries: [TranscriptEntry],
        extractSpeakerClips: Bool,
        timeout: Duration?,
        requirePreparedModels: Bool,
        mergeBoundary: TimeInterval?,
        trailingNote: String?
    ) async -> Int? {
        let systemURL = directory.appendingPathComponent("system.wav")
        guard FileManager.default.fileExists(atPath: systemURL.path) else { return nil }
        if requirePreparedModels {
            guard await identifier.hasLoadedModels() else {
                NSLog("[SerialNotes/Speakers] offline identity skipped on quit: models were not prepared")
                return nil
            }
        }

        let identified: [IdentifiedSpeaker]
        do {
            if let timeout {
                guard let result = try await Self.identifySpeakersWithTimeout(
                    identifier: identifier,
                    systemURL: systemURL,
                    candidates: candidates,
                    timeout: timeout
                ) else {
                    NSLog("[SerialNotes/Speakers] offline identity timed out after %.1fs; leaving transcript on the cheaper finalized path",
                          timeout.secondsValue)
                    return nil
                }
                identified = result
            } else {
                identified = try await identifier.identifySpeakers(inRecordingAt: systemURL, candidates: candidates)
            }
        } catch {
            NSLog("[SerialNotes/Speakers] offline identity pass failed: \(error.localizedDescription)")
            return nil
        }
        // An empty output is not a successful identity pass: leave the transcript on
        // the streaming diarizer's labels, which can still offer clips.
        guard !identified.isEmpty else { return nil }

        // Re-attribute only the system entries, using their exact ASR times before
        // Markdown truncates them to whole seconds. This also makes mic exclusion
        // source-based rather than coupled to a particular display-name set.
        #if DEBUG
        // Replay-only evidence capture for the speaker-attribution lab
        // (`SpeakerAttributionLabTests`). Inert unless the variable is set.
        if ProcessInfo.processInfo.environment["SERIAL_DEBUG_DUMP_IDENTITY"] == "1" {
            dumpIdentityInputs(directory: directory, entries: transcriptEntries, speakers: identified)
        }
        #endif
        // Per-entry voice checks cost a short diarization each; skip them on the
        // bounded quit path, where the proximity fallback is used instead.
        let verifier = requirePreparedModels ? nil : await identifier.voiceVerifier(forRecordingAt: systemURL)
        let reattribution = await SpeakerReattribution.reattributeEntries(
            transcriptEntries,
            speakers: identified,
            verifier: verifier
        )
        let reattributedEntries = reattribution.entries
        let reattributedTranscript = renderEntries(
            header: header,
            entries: reattributedEntries,
            mergeBoundary: mergeBoundary
        )
        // This write REPLACES the render endSession prepared — the note travels
        // with it so a truncated transcript can't ship looking complete.
        guard writeTranscript(reattributedTranscript, in: directory, trailingNote: trailingNote) else { return nil }

        guard extractSpeakerClips else { return 0 }
        return writeOfflineSidecar(
            directory: directory,
            identified: identified,
            transcriptEntries: reattributedEntries,
            systemURL: systemURL,
            leftoverLabelsByOriginalLabel: reattribution.leftoverLabelsByOriginalLabel
        )
    }

    private nonisolated static func identifySpeakersWithTimeout(
        identifier: OfflineSpeakerIdentifier,
        systemURL: URL,
        candidates: [SpeakerIdentityMatcher.Candidate],
        timeout: Duration
    ) async throws -> [IdentifiedSpeaker]? {
        let work = Task.detached(priority: .utility) {
            try await identifier.identifySpeakers(inRecordingAt: systemURL, candidates: candidates)
        }
        // awaitOrTimeout because `work.value` cannot be interrupted by awaiting-
        // side cancellation — the shared helper abandons the wait at the
        // deadline (nil) while the detached work is cancelled cooperatively.
        guard let outcome = await awaitOrTimeout(timeout, { await work.result }) else {
            work.cancel()
            return nil
        }
        return try outcome.get()
    }

    /// Turn the offline pass's speakers into a `speakers.json` sidecar (+ clips for the
    /// ones the user can name). Confirmed matches are already named in the transcript,
    /// so they're recorded as `.named` without a clip; suggested/anonymous get a clip
    /// and are offered. Returns the count offered (suggested + anonymous).
    private func writeOfflineSidecar(
        directory: URL,
        identified: [IdentifiedSpeaker],
        transcriptEntries: [TranscriptEntry],
        systemURL: URL,
        leftoverLabelsByOriginalLabel: [String: String]
    ) -> Int {
        guard let sampleRate = SpeakerClipExtractor.sampleRate(of: systemURL), sampleRate > 0 else { return 0 }
        let sessionFolder = directory.lastPathComponent
        var labelsByClusterID: [String: String] = [:]
        for labeled in SpeakerReattribution.labelSpeakers(identified) {
            if labelsByClusterID[labeled.clusterID] == nil {
                labelsByClusterID[labeled.clusterID] = labeled.label
            } else {
                NSLog("[SerialNotes/Speakers] duplicate offline cluster id %@ while labeling speakers; keeping first label",
                      labeled.clusterID)
            }
        }

        var detected: [DetectedSpeaker] = []
        var nameableCount = 0
        for (index, speaker) in identified.enumerated() {
            let totalSpeech = speaker.cluster.evidenceSeconds
            guard totalSpeech >= SpeakerClipExtractor.minSpeechSeconds else { continue }
            guard let label = labelsByClusterID[speaker.cluster.id] else {
                assertionFailure("Offline speaker label missing for cluster \(speaker.cluster.id)")
                continue
            }
            // Only evidence-backed speech: a zero-evidence span is the diarizer's
            // default assignment and may hold someone else's voice.
            let allSegments = speaker.cluster.segments.filter(\.hasEvidence).map { Segment(start: $0.start, end: $0.end) }

            // Only offer speech that remains in the final transcript. The final ASR
            // echo filter can intentionally remove a local voice looped into the
            // system channel; do not turn that removed echo into a phantom profile.
            let matchingEntries = SpeakerClipExtractor.survivingSystemEntries(
                for: label, in: transcriptEntries
            )
            guard !matchingEntries.isEmpty else { continue }
            let segs = SpeakerClipExtractor.segmentsCovering(
                allSegments, timestamps: matchingEntries.map(\.timestamp)
            )
            let survivingSpeech = segs.reduce(0) { $0 + $1.duration }
            guard survivingSpeech >= SpeakerClipExtractor.minSpeechSeconds else { continue }

            let state: SpeakerState
            let resolved: String?
            let suggested: String?
            switch speaker.decision {
            case let .confirmed(_, name, _): state = .named; resolved = name; suggested = nil
            case let .suggested(_, name, _): state = .suggested; resolved = nil; suggested = name
            case .anonymous: state = .pending; resolved = nil; suggested = nil
            }

            // Only speakers the user might name need an extracted clip.
            var clipFile = ""
            if state != .named {
                let frames = SpeakerClipExtractor.clipFrames(forSegments: segs, sampleRate: sampleRate)
                guard !frames.isEmpty else { continue }
                clipFile = SpeakerClipExtractor.clipFileName(forSpeakerIndex: index)
                let clipURL = SpeakerClipExtractor.clipURL(sessionFolder: sessionFolder, clipFile: clipFile)
                do {
                    try SpeakerClipExtractor.writeClip(from: systemURL, frames: frames, to: clipURL)
                } catch {
                    NSLog("[SerialNotes/Speakers] clip extract failed for \(label): \(error.localizedDescription)")
                    continue
                }
            }

            detected.append(DetectedSpeaker(
                label: label,
                speakerIndex: index,
                totalSpeechSeconds: survivingSpeech,
                sampleRate: sampleRate,
                segments: segs,
                sampleText: SpeakerClipExtractor.truncated(
                    matchingEntries.map(\.text).max(by: { $0.count < $1.count }) ?? "",
                    to: 140
                ),
                clipFile: clipFile,
                state: state,
                resolvedName: resolved,
                suggestedName: suggested))
            if state == .pending || state == .suggested {
                nameableCount += 1
            }
        }

        let leftoverDetected = extractLeftoverStreamingSpeakers(
            directory: directory,
            transcriptEntries: transcriptEntries,
            originalToLeftoverLabel: leftoverLabelsByOriginalLabel,
            systemURL: systemURL,
            sampleRate: sampleRate
        )
        detected.append(contentsOf: leftoverDetected)
        nameableCount += leftoverDetected.count

        // A fully-confirmed meeting needs no naming UI — skip the sidecar entirely.
        guard detected.contains(where: { $0.state != .named }) else { return 0 }
        detected.sort { $0.speakerIndex < $1.speakerIndex }
        let sidecar = SpeakerSidecar(
            version: SpeakerSidecar.currentVersion,
            sessionStartedAt: sessionStart ?? sessionDate ?? Date(),
            speakers: detected)
        do {
            try SpeakerClipExtractor.writeSidecar(sidecar, inSessionDirectory: directory)
        } catch {
            NSLog("[SerialNotes/Speakers] failed to write speakers.json: \(error.localizedDescription)")
            SpeakerClipExtractor.reapPendingClips(forSessionFolder: sessionFolder)
            return 0
        }
        return nameableCount
    }

    private func extractLeftoverStreamingSpeakers(
        directory: URL,
        transcriptEntries: [TranscriptEntry],
        originalToLeftoverLabel: [String: String],
        systemURL: URL,
        sampleRate: Double
    ) -> [DetectedSpeaker] {
        guard !originalToLeftoverLabel.isEmpty,
              let systemState = sideStates[.system],
              let diarizer = systemState.diarizer else { return [] }

        let sessionFolder = directory.lastPathComponent
        var detected: [DetectedSpeaker] = []
        for speaker in diarizer.timeline.speakers.values.sorted(by: { $0.index < $1.index }) {
            guard speaker.name == nil,
                  let originalLabel = systemState.speakerLabels[speaker.index],
                  let leftoverLabel = originalToLeftoverLabel[originalLabel] else { continue }

            let matchingEntries = SpeakerClipExtractor.survivingSystemEntries(
                for: leftoverLabel, in: transcriptEntries
            )
            guard !matchingEntries.isEmpty else { continue }

            let allSegments = (speaker.finalizedSegments + speaker.tentativeSegments)
                .map { Segment(start: Double($0.startTime), end: Double($0.endTime)) }
            let survivingSegments = SpeakerClipExtractor.segmentsCovering(
                allSegments, timestamps: matchingEntries.map(\.timestamp)
            )
            let survivingDuration = survivingSegments.reduce(0) { $0 + $1.duration }
            guard survivingDuration >= SpeakerClipExtractor.minSpeechSeconds else { continue }

            let frames = SpeakerClipExtractor.clipFrames(forSegments: survivingSegments, sampleRate: sampleRate)
            guard !frames.isEmpty else { continue }

            let sidecarIndex = Self.leftoverSpeakerIndexOffset + speaker.index
            let clipFile = SpeakerClipExtractor.clipFileName(forSpeakerIndex: sidecarIndex)
            let clipURL = SpeakerClipExtractor.clipURL(sessionFolder: sessionFolder, clipFile: clipFile)
            do {
                try SpeakerClipExtractor.writeClip(from: systemURL, frames: frames, to: clipURL)
            } catch {
                NSLog("[SerialNotes/Speakers] failed to extract leftover clip for \(leftoverLabel): \(error.localizedDescription)")
                continue
            }

            detected.append(DetectedSpeaker(
                label: leftoverLabel,
                speakerIndex: sidecarIndex,
                totalSpeechSeconds: survivingDuration,
                sampleRate: sampleRate,
                segments: survivingSegments,
                sampleText: SpeakerClipExtractor.truncated(
                    matchingEntries.map(\.text).max(by: { $0.count < $1.count }) ?? "",
                    to: 140
                ),
                clipFile: clipFile,
                state: .pending,
                resolvedName: nil
            ))
        }
        return detected
    }

    /// Cut a short enrollment clip for each unrecognized system-side speaker (`name == nil`)
    /// that has enough speech and actually appears in the finalized transcript, writing the
    /// clips to the app-support pending area and a `speakers.json` sidecar to the session
    /// folder. Returns the number of speakers written. Called from `endSession` while
    /// `system.wav` and the diarizer timeline are both still available.
    /// `transcriptEntries` are the exact per-fragment entries behind the final render —
    /// their sub-second timestamps anchor `segmentsCovering`, and they carry the same
    /// labels and echo filtering as the file (dropped echo lines are in neither).
    private func extractUnnamedSystemSpeakers(
        in directory: URL,
        transcriptEntries: [TranscriptEntry]
    ) -> Int {
        guard let systemState = sideStates[.system],
              let diarizer = systemState.diarizer else { return 0 }

        let systemURL = directory.appendingPathComponent("system.wav")
        guard FileManager.default.fileExists(atPath: systemURL.path),
              let sampleRate = SpeakerClipExtractor.sampleRate(of: systemURL),
              sampleRate > 0 else { return 0 }

        let sessionFolder = directory.lastPathComponent
        var detected: [DetectedSpeaker] = []

        for speaker in diarizer.timeline.speakers.values {
            // Recognized voices already carry a name; only unknown speakers are offered.
            guard speaker.name == nil else { continue }
            guard Double(speaker.speechDuration) >= SpeakerClipExtractor.minSpeechSeconds else { continue }
            // Use the rendered label string (assignment-order "Person N"), not the index.
            // Require the label to actually appear in the final entries (lines dropped as
            // echo are absent from them, so the speaker is genuinely present).
            guard let label = systemState.speakerLabels[speaker.index] else { continue }
            let labelEntries = SpeakerClipExtractor.survivingSystemEntries(
                for: label, in: transcriptEntries
            )
            guard !labelEntries.isEmpty else { continue }

            // Restrict the clip to segments around lines that survived the echo filter, so a
            // phantom system speaker (the local user's voice echoed onto the system channel)
            // whose lines were mostly dropped doesn't contribute its echoed audio. Gate on
            // the *surviving* speech, not the raw diarizer timeline.
            let allSegments = (speaker.finalizedSegments + speaker.tentativeSegments)
                .map { Segment(start: Double($0.startTime), end: Double($0.endTime)) }
            let survivingSegments = SpeakerClipExtractor.segmentsCovering(
                allSegments, timestamps: labelEntries.map(\.timestamp)
            )
            let survivingDuration = survivingSegments.reduce(0) { $0 + $1.duration }
            guard survivingDuration >= SpeakerClipExtractor.minSpeechSeconds else { continue }

            let frames = SpeakerClipExtractor.clipFrames(forSegments: survivingSegments, sampleRate: sampleRate)
            guard !frames.isEmpty else { continue }

            let clipFile = SpeakerClipExtractor.clipFileName(forSpeakerIndex: speaker.index)
            let clipURL = SpeakerClipExtractor.clipURL(sessionFolder: sessionFolder, clipFile: clipFile)
            do {
                try SpeakerClipExtractor.writeClip(from: systemURL, frames: frames, to: clipURL)
            } catch {
                NSLog("[SerialNotes/Speakers] failed to extract clip for \(label): \(error.localizedDescription)")
                continue
            }

            let sampleText = labelEntries.map(\.text).max(by: { $0.count < $1.count }) ?? ""
            detected.append(DetectedSpeaker(
                label: label,
                speakerIndex: speaker.index,
                totalSpeechSeconds: survivingDuration,
                sampleRate: sampleRate,
                segments: survivingSegments,
                sampleText: SpeakerClipExtractor.truncated(sampleText, to: 140),
                clipFile: clipFile,
                state: .pending,
                resolvedName: nil
            ))
        }

        guard !detected.isEmpty else { return 0 }
        detected.sort { $0.speakerIndex < $1.speakerIndex }

        let sidecar = SpeakerSidecar(
            version: SpeakerSidecar.currentVersion,
            sessionStartedAt: sessionStart ?? sessionDate ?? Date(),
            speakers: detected
        )
        do {
            try SpeakerClipExtractor.writeSidecar(sidecar, inSessionDirectory: directory)
        } catch {
            NSLog("[SerialNotes/Speakers] failed to write speakers.json: \(error.localizedDescription)")
            SpeakerClipExtractor.reapPendingClips(forSessionFolder: sessionFolder)
            return 0
        }
        return detected.count
    }

    private func deleteAudioFiles(in directory: URL) {
        let fm = FileManager.default
        for name in ["system.wav", "mic.wav"] {
            let url = directory.appendingPathComponent(name)
            do {
                try fm.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Already absent (e.g., mic permission denied so mic.wav never opened) — fine.
            } catch {
                NSLog("[SerialNotes/Transcription] failed to delete \(name): \(error.localizedDescription)")
            }
        }
    }

    /// Splices manual notes + summary + action items between the header and the
    /// first entry. Returns whether non-empty manual notes ended up in
    /// transcript.md (freshly spliced or already present) — false when the notes
    /// were empty, the transcript was unreadable, or the write failed.
    private func spliceTopSections(
        sessionDirectory: URL,
        header: String,
        settings: SummarySettings.Snapshot,
        summaryCutoff: TimeInterval?,
        manualNotesMarkdown: String?
    ) async -> Bool {
        let manualSection = TranscriptFormatter.manualNotesSection(manualNotesMarkdown)
        let hasNotes = !manualSection.isEmpty
        let shouldGenerateSummary = settings.generateSummary || settings.generateActionItems
        guard hasNotes || shouldGenerateSummary else { return false }

        let transcriptURL = sessionDirectory.appendingPathComponent("transcript.md")
        guard let fileText = try? String(contentsOf: transcriptURL, encoding: .utf8) else { return false }
        guard fileText.hasPrefix(header) else { return false }

        let body = String(fileText.dropFirst(header.count))

        // Idempotency is per section: a previous endSession (or future
        // regenerate-summary call) skips only what it already spliced, so
        // pending notes still land above an existing generated block instead of
        // being reported as a failure.
        if body.contains("## Notes\n") {
            return hasNotes
        }
        if body.contains("## Summary\n") || body.contains("## Action items\n") {
            guard hasNotes else { return false }
            return write(header + manualSection + body, to: transcriptURL)
        }

        var result = SummaryResult.empty
        if shouldGenerateSummary,
           let summarizer = summarizer ?? TranscriptSummarizerFactory.make() {
            let summaryBody = TranscriptFormatter.summaryInput(from: body, cutoff: summaryCutoff)
            let trimmedSummaryBody = summaryBody.trimmingCharacters(in: .whitespacesAndNewlines)
            if SummarizerTextProcessing.wordCount(trimmedSummaryBody) >= SummarizerTextProcessing.minSummaryInputWords {
                result = await summarizer.summarize(
                    transcript: trimmedSummaryBody,
                    generateSummary: settings.generateSummary,
                    generateActionItems: settings.generateActionItems
                )
                lastSummaryDiagnostics = result.diagnostics
            }
        }

        let sections = TranscriptFormatter.topSections(manualNotes: manualNotesMarkdown, summary: result)
        guard !sections.isEmpty else { return false }
        return write(header + sections + body, to: transcriptURL) && hasNotes
    }

    private func write(_ content: String, to transcriptURL: URL) -> Bool {
        do {
            try content.write(to: transcriptURL, atomically: true, encoding: String.Encoding.utf8)
            return true
        } catch {
            NSLog("[SerialNotes/Transcription] failed to write spliced transcript: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Audio Input

    func processMicAudio(_ captured: CapturedAudioBuffer) async {
        await processAudio(captured, source: .mic)
    }

    func processSystemAudio(_ captured: CapturedAudioBuffer) async {
        await processAudio(captured, source: .system)
    }

    private func processAudio(_ captured: CapturedAudioBuffer, source: AudioSide) async {
        // Ingest gate first — see acceptingStreamingAudio. Buffers outside the
        // startSession→endSession window must not touch per-side state.
        guard acceptingStreamingAudio else { return }
        let state = sideState(for: source)
        guard let asr = state.asr else { return }
        let buffer = captured.buffer
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return }
        let sampleRate = buffer.format.sampleRate

        if state.sampleRate == 0 { state.sampleRate = sampleRate }
        state.samplesProcessed += frameCount

        if let diarizer = state.diarizer {
            do {
                try addAudio(buffer, to: diarizer, sourceSampleRate: sampleRate)
                state.diarizerSamplesSinceProcess += frameCount
                if shouldProcessDiarizer(samplesSinceProcess: state.diarizerSamplesSinceProcess, sampleRate: sampleRate) {
                    _ = try diarizer.process()
                    state.diarizerSamplesSinceProcess = 0
                }
            } catch {
                handleDiarizerError(error, source: source, state: state)
            }
        }

        do {
            _ = try await asr.process(audioBuffer: buffer)
            state.streamingASRConsecutiveFailures = 0
        } catch {
            await handleStreamingASRError(error, source: source, stage: "process")
        }
    }

    private func handleDiarizerError(_ error: Error, source: AudioSide, state: SideState) {
        state.diarizerConsecutiveFailures += 1
        NSLog(
            "[SerialNotes/Transcription] live diarizer \(source.logName) failed (\(state.diarizerConsecutiveFailures) consecutive): \(diagnosticDescription(for: error))"
        )

        // Speaker labels are best-effort. Avoid surfacing raw Core ML errors in
        // the UI; the ASR path can still produce a transcript without diarizer
        // output, and `LSEENDDiarizer` clears pending audio on failed process().
    }

    private func handleStreamingASRError(_ error: Error, source: AudioSide, stage: String) async {
        let state = sideState(for: source)
        state.streamingASRConsecutiveFailures += 1
        NSLog(
            "[SerialNotes/Transcription] live ASR \(source.logName) \(stage) failed (\(state.streamingASRConsecutiveFailures) consecutive): \(diagnosticDescription(for: error))"
        )

        // FluidAudio's streaming manager keeps its buffered audio if Core ML
        // throws during prediction. Reset this side so the next callback starts
        // from fresh audio instead of retrying the same failed chunk forever.
        await state.asr?.reset()
        state.lastUtteranceEndSamples = state.samplesProcessed

        guard state.streamingASRConsecutiveFailures == Self.streamingErrorReportThreshold else {
            return
        }
        onError?(TranscriptionError.streamingTranscriptionDegraded)
    }

    private nonisolated func diagnosticDescription(for error: Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain)(\(nsError.code)): \(nsError.localizedDescription)"
    }

    // MARK: - EOU Handlers

    private func handleUtterance(_ text: String, source: AudioSide) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let state = sideState(for: source)
        let currentSamples = state.samplesProcessed
        let previousEndSamples = state.lastUtteranceEndSamples
        state.lastUtteranceEndSamples = currentSamples
        let sampleRate = state.sampleRate
        let asr = state.asr
        await asr?.reset()

        if !trimmed.isEmpty {
            enqueueUtteranceEntry(
                trimmed,
                source: source,
                previousEndSamples: previousEndSamples,
                currentSamples: currentSamples,
                sampleRate: sampleRate
            )
        }
    }

    private func enqueueFinalUtterance(_ text: String, source: AudioSide) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let previousEndSamples: Int
        let currentSamples: Int
        let sampleRate: Double
        let state = sideState(for: source)
        previousEndSamples = state.lastUtteranceEndSamples
        currentSamples = state.samplesProcessed
        sampleRate = state.sampleRate
        state.lastUtteranceEndSamples = currentSamples

        enqueueUtteranceEntry(
            trimmed,
            source: source,
            previousEndSamples: previousEndSamples,
            currentSamples: currentSamples,
            sampleRate: sampleRate
        )
    }

    /// Shared tail of both EOU handlers: attribute the utterance at its window
    /// midpoint and enqueue the punctuation rewrite. One home for the
    /// timestamp/end derivation so the live path and the stop-drain path can't
    /// drift apart.
    private func enqueueUtteranceEntry(
        _ text: String,
        source: AudioSide,
        previousEndSamples: Int,
        currentSamples: Int,
        sampleRate: Double
    ) {
        let midpoint = midpointTime(
            lastEndSamples: previousEndSamples,
            currentSamples: currentSamples,
            sampleRate: sampleRate
        )
        let speaker = currentSpeaker(for: source, at: midpoint)
        enqueueRewrittenEntry(
            source: source,
            speaker: speaker,
            text: text,
            timestamp: midpoint,
            end: windowEnd(currentSamples: currentSamples, sampleRate: sampleRate)
        )
    }

    private func enqueueRewrittenEntry(
        source: AudioSide,
        speaker: String,
        text: String,
        timestamp: TimeInterval,
        end: TimeInterval
    ) {
        guard let sessionID = activeSessionID else { return }
        let rewriter = rewriter
        activeRewriteTaskCount += 1
        inflightRewriteTimestamps.append(timestamp)
        let task = Task.detached { [weak self] in
            let restored = await rewriter?.rewrite(text) ?? text
            // If endSession cancelled us mid-rewrite, the entry is still valid
            // (heuristic punctuation kicked in inside the rewriter on
            // cancellation), but skip the actor write — the session is already
            // tearing down and we don't want to race the splice or final
            // render. The drain has already accounted for our slot.
            if Task.isCancelled { return }
            let entry = TranscriptEntry(source: source, speaker: speaker, text: restored, timestamp: timestamp, end: end)
            await self?.appendRewrittenEntry(entry, sessionID: sessionID)
            await self?.rewriteTaskFinished(sessionID: sessionID)
        }
        rewriteTasks.append(task)
    }

    private func appendRewrittenEntry(_ entry: TranscriptEntry, sessionID: UUID) {
        // Stale rewrite from a prior session: its tracker was already wiped by
        // startSession's removeAll. Don't remove anything here — a same-valued
        // timestamp in the new session would otherwise have its slot stolen.
        guard sessionID == activeSessionID else { return }
        if let idx = inflightRewriteTimestamps.firstIndex(of: entry.timestamp) {
            inflightRewriteTimestamps.remove(at: idx)
        }
        // Defensive — with the in-flight floor in flushOldEntries, this guard
        // should be unreachable. Keep it as belt-and-braces so a regression can't
        // double-write.
        guard entry.timestamp >= lastFlushedTimestamp else { return }
        pendingEntries.append(entry)
        flushOldEntries()
    }

#if DEBUG
    /// Writes the exact inputs the offline re-attribution saw — final entries
    /// with sub-second timing and the offline speakers with per-span evidence —
    /// to `debug-identity.json`. Replay evidence for `SpeakerAttributionLabTests`;
    /// never compiled into release builds.
    private func dumpIdentityInputs(directory: URL, entries: [TranscriptEntry], speakers: [IdentifiedSpeaker]) {
        struct Dump: Encodable {
            struct Entry: Encodable { let source: String; let speaker: String; let text: String; let timestamp: Double; let end: Double }
            struct Speaker: Encodable { let id: String; let decision: String; let embedding: [Float]; let segments: [[Double]] }
            let entries: [Entry]
            let offlineSpeakers: [Speaker]
        }
        let dump = Dump(
            entries: entries.map {
                .init(source: $0.source == .system ? "system" : "mic", speaker: $0.speaker, text: $0.text, timestamp: $0.timestamp, end: $0.end)
            },
            offlineSpeakers: speakers.map { speaker in
                let decision: String
                switch speaker.decision {
                case .confirmed(_, let name, let similarity): decision = "confirmed \(name) \(similarity)"
                case .suggested(_, let name, let similarity): decision = "suggested \(name) \(similarity)"
                case .anonymous: decision = "anonymous"
                }
                return .init(id: speaker.cluster.id, decision: decision, embedding: speaker.cluster.embedding,
                             segments: speaker.cluster.segments.map { [$0.start, $0.end, Double($0.quality)] })
            }
        )
        if let data = try? JSONEncoder().encode(dump) {
            try? data.write(to: directory.appendingPathComponent("debug-identity.json"))
        }
    }

    // MARK: - Test hooks (debug builds only)
    //
    // The rewrite drain's deadline is a property of `drainRewriteTasks` alone —
    // it needs an in-flight rewrite and nothing else. Standing up a real session
    // to reach it would drag in FluidAudio model loading and on-disk transcript
    // state, which would make the regression slow and would test the wrong
    // thing. These hooks prime only the fields the drain actually reads, and
    // spawn the rewrite through the production path (`enqueueRewrittenEntry`)
    // so the bookkeeping under test is the real bookkeeping.

    /// Give the service just enough session identity for `enqueueRewrittenEntry`
    /// to accept work. No models, no transcript handle — `writeEntries` already
    /// no-ops without one.
    func primeRewriteDrainForTesting(rewriter: any TranscriptRewriter) {
        activeSessionID = UUID()
        self.rewriter = rewriter
    }

    /// Spawn one detached rewrite through the production path.
    func spawnRewriteForTesting(text: String, timestamp: TimeInterval) {
        enqueueRewrittenEntry(
            source: .mic,
            speaker: "You",
            text: text,
            timestamp: timestamp,
            end: timestamp + 1
        )
    }

    /// Await the real drain, deadline and all.
    func drainRewriteTasksForTesting() async {
        await drainRewriteTasks()
    }

    var activeRewriteTaskCountForTesting: Int { activeRewriteTaskCount }
#endif

    private func drainRewriteTasks() async {
        guard activeRewriteTaskCount > 0 else {
            rewriteTasks.removeAll()
            return
        }

        // Race the natural drain against a hard timeout. Drain resumes when
        // every detached rewrite calls `rewriteTaskFinished`. The timeout is
        // a safety net so a wedged on-device FM call can't hang the user's
        // "Stop" press indefinitely. On timeout we cancel the remaining tasks
        // and resume any waiting continuations so endSession can proceed.
        //
        // This *must* use the resume-once gate rather than a task group, and the
        // ordering is the reason. `awaitNaturalDrain` parks on a checked
        // continuation that only `resumeRewriteDrainContinuations` can resume —
        // cancellation cannot. A task group does not return until every child
        // completes, so the timeout branch below (which is what finally resumes
        // that continuation, via `cancelOutstandingRewriteTasks`) sat behind a
        // child that was waiting for it: a deadlock that made the 5s bound on
        // Stop hold only when the wedged rewrite happened to finish anyway.
        // `awaitOrTimeout` returns on the deadline and leaves the waiter parked
        // for us to release here, breaking the cycle.
        // Explicit `-> Void` so this picks the Bool convenience overload rather
        // than inferring `T == Void?` from the optional-chained call.
        let drained = await awaitOrTimeout(Self.rewriteDrainTimeout) { [weak self] () async -> Void in
            guard let self else { return }
            await self.awaitNaturalDrain()
        }

        if !drained {
            NSLog("[SerialNotes/Transcription] rewrite drain timed out after %.1fs — cancelling %d pending task(s)",
                  Double(Self.rewriteDrainTimeout.components.seconds),
                  activeRewriteTaskCount)
            cancelOutstandingRewriteTasks()
        } else {
            rewriteTasks.removeAll()
        }
    }

    /// Park until every in-flight rewrite has reported in. Resumable *only* by
    /// `resumeRewriteDrainContinuations` — task cancellation does not resume a
    /// checked continuation, which is why `drainRewriteTasks` bounds its own
    /// wait rather than trying to cancel this. A caller that gives up leaves its
    /// continuation parked here; the timeout path resumes it immediately after,
    /// so the orphaned waiter always unwinds exactly once.
    private func awaitNaturalDrain() async {
        // Re-check before parking. `drainRewriteTasks` reads the count, then
        // hands this call to a fresh task, so the last rewrite can finish in the
        // gap — resuming a continuation list that is still empty. Parking after
        // that would wait out the entire deadline for work that is already done,
        // turning every fast finalization into a 5s stall. The guard and the
        // append below both run on the actor with no suspension between them, so
        // `rewriteTaskFinished` cannot interleave.
        guard activeRewriteTaskCount > 0 else { return }
        await withCheckedContinuation { continuation in
            rewriteDrainContinuations.append(continuation)
        }
    }

    private func cancelOutstandingRewriteTasks() {
        for task in rewriteTasks { task.cancel() }
        rewriteTasks.removeAll()
        // The cancelled detached tasks short-circuit before calling
        // rewriteTaskFinished, so reset the bookkeeping inline and resume
        // anything still waiting on the drain continuation.
        activeRewriteTaskCount = 0
        inflightRewriteTimestamps.removeAll()
        resumeRewriteDrainContinuations()
    }

    private func rewriteTaskFinished(sessionID: UUID) {
        guard sessionID == activeSessionID else { return }
        activeRewriteTaskCount = max(0, activeRewriteTaskCount - 1)
        guard activeRewriteTaskCount == 0 else { return }
        resumeRewriteDrainContinuations()
    }

    private func resumeRewriteDrainContinuations() {
        let continuations = rewriteDrainContinuations
        rewriteDrainContinuations.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }

    // MARK: - Speaker Lookup

    private func currentSpeaker(
        for source: AudioSide,
        at time: TimeInterval,
        validThrough: TimeInterval? = nil
    ) -> String {
        // Beyond the streaming feed's coverage the diarizer timeline is blind —
        // `speakerInfo`'s most-recently-ended fallback would pin the whole
        // undrained tail on whoever happened to speak last. Use the side default.
        if let validThrough, time > validThrough {
            return labelForSpeaker(0, source: source)
        }
        guard let diarizer = sideStates[source]?.diarizer else {
            return labelForSpeaker(0, source: source)
        }
        if let (idx, name) = speakerInfo(in: diarizer, at: time) {
            if let name, !name.isEmpty { return name }
            return labelForSpeaker(idx, source: source)
        }
        return labelForSpeaker(0, source: source)
    }

    /// Find the diarizer's best guess of who was speaking at `time`, along with
    /// the enrolled name if one was primed at session start.
    /// Preference: segment covering time → most recently ended segment.
    private nonisolated func speakerInfo(in diarizer: LSEENDDiarizer, at time: TimeInterval) -> (index: Int, name: String?)? {
        let timeline = diarizer.timeline
        let timeFloat = Float(time)

        for (_, speaker) in timeline.speakers {
            for segment in speaker.finalizedSegments + speaker.tentativeSegments {
                if segment.startTime <= timeFloat && timeFloat <= segment.endTime {
                    return (segment.speakerIndex, speaker.name)
                }
            }
        }

        var bestMatch: (index: Int, name: String?, endTime: Float)?
        for speaker in timeline.speakers.values {
            for segment in speaker.finalizedSegments + speaker.tentativeSegments
            where segment.endTime <= timeFloat {
                if bestMatch == nil || segment.endTime > bestMatch!.endTime {
                    bestMatch = (segment.speakerIndex, speaker.name, segment.endTime)
                }
            }
        }
        return bestMatch.map { ($0.index, $0.name) }
    }

    private func labelForSpeaker(_ speakerIndex: Int, source: AudioSide) -> String {
        let state = sideState(for: source)
        if let label = state.speakerLabels[speakerIndex] { return label }

        let label: String
        switch source {
        case .system:
            label = "Person \(state.nextSystemPersonNumber)"
            state.nextSystemPersonNumber += 1
        case .mic:
            // The first mic voice is assumed to be the user — unless their own
            // voice is enrolled, in which case the diarizer names them via the
            // enrollment match and an unmatched mic index is someone *else* in
            // the room, who must not inherit the primary name. (On calls the
            // final render still collapses stray "Voice N" mic labels back to
            // the primary name — see normalizeMicLabels.)
            if !state.micSeenPrimarySpeaker && enrolledMicNames.isEmpty {
                label = micPrimaryName
                state.micSeenPrimarySpeaker = true
            } else {
                label = "Voice \(state.nextMicVoiceNumber)"
                state.nextMicVoiceNumber += 1
            }
        }

        state.speakerLabels[speakerIndex] = label
        return label
    }

    // MARK: - Transcript Flushing

    private func flushOldEntries() {
        let cutoff = max(lastFlushedTimestamp, currentAudioTime() - Self.flushDelaySeconds)
        // Hold back any entry at or after the earliest in-flight rewrite's timestamp
        // — otherwise the rewrite, when it eventually arrives, would be silently
        // dropped by writeEntries' `>= lastFlushedTimestamp` guard.
        let inflightFloor = inflightRewriteTimestamps.min() ?? .greatestFiniteMagnitude

        let ready = pendingEntries
            .filter { $0.timestamp <= cutoff && $0.timestamp < inflightFloor }
            .sorted()
        pendingEntries.removeAll { $0.timestamp <= cutoff && $0.timestamp < inflightFloor }

        writeEntries(ready)
    }

    private func flushAllEntries() {
        let sorted = pendingEntries.sorted()
        pendingEntries.removeAll()
        writeEntries(sorted)
    }

    private func writeEntries(_ entries: [TranscriptEntry]) {
        guard let handle = transcriptHandle else { return }
        var data = Data()
        var newestProcessedTimestamp = lastFlushedTimestamp
        for entry in entries {
            guard entry.timestamp >= lastFlushedTimestamp else { continue }
            newestProcessedTimestamp = max(newestProcessedTimestamp, entry.timestamp)
            guard shouldWriteEntry(entry) else { continue }
            let line = TranscriptFormatter.entry(
                speaker: entry.speaker,
                timestamp: entry.timestamp,
                text: entry.text
            )
            data.append(Data(line.utf8))
            streamingEntryCount += 1
            streamingEntrySources.insert(entry.source)
            finalTranscriptEntries.append(entry)
        }
        if !data.isEmpty {
            handle.write(data)
        }
        lastFlushedTimestamp = newestProcessedTimestamp
    }

    /// Build a high-accuracy render if it covers every source the streaming
    /// transcript captured. The caller owns writing it so the offline identity pass
    /// can replace labels from the returned exact entries before summaries are made.
    /// The final rendered transcript plus which sides had to fall back to
    /// streaming entries (final ASR produced nothing for them under incomplete
    /// coverage) — those sides drive the interruption-note decision.
    private struct HighAccuracyResult {
        let render: RenderedTranscript
        let mergedStreamingSides: Set<AudioSide>
    }

    private func highAccuracyTranscript(header: String, mergeBoundary: TimeInterval?) async -> HighAccuracyResult? {
        guard let sessionDirectory else { return nil }

        do {
            var entries = try await highAccuracyTranscriptEntries(sessionDirectory: sessionDirectory)
            guard !entries.isEmpty else { return nil }

            // Under incomplete coverage the "keep streaming wholesale" fallback
            // below is off the table (a partial stream must never stand as the
            // complete transcript), so a source the final pass missed would
            // vanish outright — merge that source's streaming entries instead.
            // renderTranscript sorts, so merged entries interleave correctly.
            var mergedSides: Set<AudioSide> = []
            if Self.hasIncompleteCoverage(streamingCoverage) {
                let finalSources = Set(entries.map(\.source))
                mergedSides = streamingEntrySources.subtracting(finalSources)
                if !mergedSides.isEmpty {
                    entries += finalTranscriptEntries.filter { mergedSides.contains($0.source) }
                    NSLog("[SerialNotes/Transcription] final ASR missed %d source(s) under partial coverage — merged their streaming entries", mergedSides.count)
                }
            }

            let rendered = renderTranscript(header: header, entries: entries, mergeBoundary: mergeBoundary)
            guard rendered.entryCount > 0, rendered.text != header else { return nil }
            guard shouldReplaceStreamingTranscript(with: rendered) else {
                NSLog("[SerialNotes/Transcription] keeping streaming transcript because final pass missed a recorded source")
                return nil
            }
            return HighAccuracyResult(render: rendered, mergedStreamingSides: mergedSides)
        } catch {
            NSLog("[SerialNotes/Transcription] high-accuracy final transcript skipped: \(error.localizedDescription)")
            return nil
        }
    }

    private func highAccuracyTranscriptEntries(sessionDirectory: URL) async throws -> [TranscriptEntry] {
        let models = try await finalAsrModels()

        let micURL = sessionDirectory.appendingPathComponent("mic.wav")
        let systemURL = sessionDirectory.appendingPathComponent("system.wav")
        async let micEntries = highAccuracyEntriesIfPresent(
            from: micURL,
            models: models,
            transcriptSource: .mic
        )
        async let systemEntries = highAccuracyEntriesIfPresent(
            from: systemURL,
            models: models,
            transcriptSource: .system
        )

        let entries = try await (micEntries, systemEntries)
        return (entries.0 + entries.1).sorted()
    }

    private func highAccuracyEntriesIfPresent(
        from url: URL,
        models: AsrModels,
        transcriptSource: AudioSide
    ) async throws -> [TranscriptEntry] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard finalAudioIsLongEnough(url) else {
            NSLog("[SerialNotes/Transcription] skipping final ASR for short audio file: \(url.lastPathComponent)")
            return []
        }

        do {
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            // The manager no longer keeps per-source decoder state; a fresh
            // state per file matches the old per-source isolation exactly.
            var decoderState = try TdtDecoderState()
            let result = try await manager.transcribe(url, decoderState: &decoderState)
            return finalEntries(from: result, source: transcriptSource)
        } catch ASRError.invalidAudioData {
            NSLog("[SerialNotes/Transcription] skipping final ASR for invalid audio file: \(url.lastPathComponent)")
            return []
        }
    }

    private func finalEntries(from result: ASRResult, source: AudioSide) -> [TranscriptEntry] {
        let validThrough = streamingCoverage[source]?.validThroughSeconds
        return FinalTranscriptSegmenter.segments(from: result).map { segment in
            return TranscriptEntry(
                source: source,
                speaker: currentSpeaker(for: source, at: segment.midpoint, validThrough: validThrough),
                text: segment.text,
                timestamp: segment.start,
                end: segment.end
            )
        }
    }

    private func renderTranscript(
        header: String,
        entries: [TranscriptEntry],
        mergeBoundary: TimeInterval?
    ) -> RenderedTranscript {
        // The final pass holds every entry, so we can use dominance-aware
        // cross-channel echo removal instead of the streaming path's incremental,
        // one-directional heuristic — this also catches system-side echo of the
        // local user (phantom "Person N") that the streaming filter can't touch.
        let sorted = entries.sorted()
        let filtered = CrossChannelEchoFilter.filterEchoes(
            sorted,
            windowSeconds: Self.echoFilterWindowSeconds,
            containmentThreshold: Self.echoFilterContainmentThreshold,
            minWords: Self.echoFilterMinWords
        )

        // On a remote call (system audio present), collapse the mic to the single
        // primary speaker (the user's preferred name, or "You") so any echo the filter
        // missed isn't surfaced as a phantom "Voice N". Must run after the filter — see
        // normalizeMicLabels. In-person sessions (no system audio) skip this so
        // co-located speakers keep distinct labels.
        let systemAudioActive = sorted.contains { $0.source == .system }
        let kept = CrossChannelEchoFilter.normalizeMicLabels(
            filtered,
            collapseToPrimary: systemAudioActive,
            primaryName: micPrimaryName,
            enrolledMicNames: enrolledMicNames
        )

        return RenderedTranscript(
            text: renderEntries(header: header, entries: kept, mergeBoundary: mergeBoundary),
            entryCount: kept.count,
            sources: Set(kept.map(\.source)),
            entries: kept
        )
    }

    /// Render an already-filtered/attributed set of exact entries without applying
    /// echo filtering again. Used after offline re-attribution, which must preserve
    /// the final render's source membership while only changing system labels.
    /// Consecutive same-speaker entries merge into one block here — presentation
    /// only; callers keep the exact per-fragment entries for downstream timing work.
    /// `mergeBoundary` (the auto-stop summary cutoff) is a timestamp merging never
    /// crosses, so the whole-block cutoff filter in `summaryInput` keeps its
    /// per-fragment precision.
    private func renderEntries(
        header: String,
        entries: [TranscriptEntry],
        mergeBoundary: TimeInterval?
    ) -> String {
        var transcript = header
        for entry in TranscriptTurnMerger.mergedTurns(entries.sorted(), boundary: mergeBoundary) {
            transcript += TranscriptFormatter.entry(
                speaker: entry.speaker,
                timestamp: entry.timestamp,
                text: entry.text
            )
        }
        return transcript
    }

    /// The transcript writer owns the trailing interruption note: every path
    /// that puts a final render on disk passes the session's note through here,
    /// so no future write site can silently ship a truncated transcript marked
    /// complete by forgetting a manual append.
    @discardableResult
    private func writeTranscript(_ text: String, in directory: URL?, trailingNote: String? = nil) -> Bool {
        guard let directory else { return false }
        var output = text
        if let trailingNote {
            output += trailingNote
        }
        do {
            try output.write(
                to: directory.appendingPathComponent("transcript.md"),
                atomically: true,
                encoding: .utf8
            )
            return true
        } catch {
            onError?(error)
            return false
        }
    }

    /// Marker appended to a transcript whose streaming feed was cut short and
    /// that the high-accuracy pass couldn't regenerate from the WAVs.
    static let truncatedTranscriptNote =
        "\n*Transcription was interrupted — the end of this recording is missing from the transcript.*\n"

    private func shouldReplaceStreamingTranscript(with rendered: RenderedTranscript) -> Bool {
        Self.shouldReplaceStreamingTranscript(
            streamingEntryCount: streamingEntryCount,
            streamingSources: streamingEntrySources,
            renderedEntryCount: rendered.entryCount,
            renderedSources: rendered.sources,
            coverage: streamingCoverage
        )
    }

    /// Pure decision behind the final-render swap, extracted for unit tests.
    static func shouldReplaceStreamingTranscript(
        streamingEntryCount: Int,
        streamingSources: Set<AudioSide>,
        renderedEntryCount: Int,
        renderedSources: Set<AudioSide>,
        coverage: [AudioSide: StreamingCoverage]
    ) -> Bool {
        guard streamingEntryCount > 0 else { return true }
        // An incomplete streaming feed must never masquerade as the complete
        // transcript: the final pass reads the full WAVs (plus merged streaming
        // entries for any source it missed), so prefer it whenever it produced
        // anything.
        if hasIncompleteCoverage(coverage) {
            return renderedEntryCount > 0
        }
        return streamingSources.isSubset(of: renderedSources)
    }

    /// True when any side's streaming feed was cut short.
    static func hasIncompleteCoverage(_ coverage: [AudioSide: StreamingCoverage]) -> Bool {
        coverage.values.contains { !$0.isComplete }
    }

    /// Whether the written transcript must carry the interruption note: some of
    /// its content came from the streaming pipeline — a merged side on the
    /// high-accuracy path, or everything on the fallback path — *and* that
    /// content's feed was cut short. Pure — unit-tested.
    static func interruptionNoteApplies(
        mergedStreamingSides: Set<AudioSide>,
        usedFallbackStreamingRender: Bool,
        coverage: [AudioSide: StreamingCoverage]
    ) -> Bool {
        if usedFallbackStreamingRender {
            return hasIncompleteCoverage(coverage)
        }
        return mergedStreamingSides.contains { !(coverage[$0]?.isComplete ?? true) }
    }

    private func shouldWriteEntry(_ entry: TranscriptEntry) -> Bool {
        switch entry.source {
        case .system:
            streamingEchoContext.recordSystemEntry(
                entry,
                lookbackSeconds: Self.echoSuppressionLookbackSeconds,
                maxEntries: Self.maxEchoSuppressionSystemEntries
            )
            return true
        case .mic:
            return !streamingEchoContext.shouldSuppressMicEntry(
                entry,
                lookbackSeconds: Self.echoSuppressionLookbackSeconds
            )
        }
    }

    // MARK: - Final ASR

    private func prefetchFinalAsrModelsIfNeeded() {
        guard cachedFinalAsrModels == nil else { return }
        guard finalAsrModelsTask == nil else { return }
        finalAsrModelsTask = Task {
            try await AsrModels.downloadAndLoad(
                configuration: ModelComputePolicy.configuration(),
                version: .v2
            )
        }
    }

    private func finalAsrModels() async throws -> AsrModels {
        if let cachedFinalAsrModels {
            return cachedFinalAsrModels
        }
        prefetchFinalAsrModelsIfNeeded()
        guard let task = finalAsrModelsTask else {
            throw TranscriptionError.modelsNotLoaded
        }

        do {
            let models = try await task.value
            cachedFinalAsrModels = models
            finalAsrModelsTask = nil
            return models
        } catch {
            finalAsrModelsTask = nil
            throw error
        }
    }

    // MARK: - Helpers

    private func sideState(for source: AudioSide) -> SideState {
        if let state = sideStates[source] { return state }
        let state = SideState()
        sideStates[source] = state
        return state
    }

    private func addAudio(
        _ buffer: AVAudioPCMBuffer,
        to diarizer: LSEENDDiarizer,
        sourceSampleRate: Double
    ) throws {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, let data = buffer.floatChannelData?[0] else { return }
        let samples = UnsafeBufferPointer(start: data, count: frameCount)
        try diarizer.addAudio(samples, sourceSampleRate: sourceSampleRate)
    }

    private nonisolated func shouldProcessDiarizer(
        samplesSinceProcess: Int,
        sampleRate: Double
    ) -> Bool {
        guard sampleRate > 0 else { return false }
        return samplesSinceProcess >= Int(sampleRate * Self.diarizerProcessInterval)
    }

    private func currentAudioTime() -> TimeInterval {
        let times = AudioSide.allCases.map { source -> TimeInterval in
            guard let state = sideStates[source] else { return 0 }
            guard state.sampleRate > 0 else { return 0 }
            return TimeInterval(state.samplesProcessed) / state.sampleRate
        }
        // Use the leading stream as the session clock so one active side can flush while the other is silent or unavailable.
        return times.max() ?? 0
    }

    private nonisolated func finalAudioIsLongEnough(_ url: URL) -> Bool {
        do {
            let audioFile = try AVAudioFile(forReading: url)
            let sampleRate = audioFile.processingFormat.sampleRate
            guard sampleRate > 0 else { return false }
            let duration = Double(audioFile.length) / sampleRate
            return duration >= Self.minimumFinalAudioDuration
        } catch {
            return false
        }
    }

    private nonisolated func midpointTime(
        lastEndSamples: Int,
        currentSamples: Int,
        sampleRate: Double
    ) -> TimeInterval {
        guard sampleRate > 0 else { return 0 }
        let midSample = (lastEndSamples + currentSamples) / 2
        return TimeInterval(midSample) / sampleRate
    }

    private nonisolated func windowEnd(
        currentSamples: Int,
        sampleRate: Double
    ) -> TimeInterval {
        guard sampleRate > 0 else { return 0 }
        return TimeInterval(currentSamples) / sampleRate
    }

}

// MARK: - Supporting Types

enum AudioSide: CaseIterable, Hashable, Sendable {
    case mic
    case system

    var sortOrder: Int {
        switch self {
        case .system: return 0
        case .mic: return 1
        }
    }

    var logName: String {
        switch self {
        case .mic: return "mic"
        case .system: return "system"
        }
    }
}

private final class SideState {
    var asr: StreamingEouAsrManager?
    var diarizer: LSEENDDiarizer?
    var samplesProcessed = 0
    var sampleRate: Double = 0
    var lastUtteranceEndSamples = 0
    var diarizerSamplesSinceProcess = 0
    var speakerLabels: [Int: String] = [:]
    var nextSystemPersonNumber = 1
    var micSeenPrimarySpeaker = false
    var nextMicVoiceNumber = 2
    var streamingASRConsecutiveFailures = 0
    var diarizerConsecutiveFailures = 0

    func resetSession() {
        samplesProcessed = 0
        sampleRate = 0
        lastUtteranceEndSamples = 0
        diarizerSamplesSinceProcess = 0
        speakerLabels = [:]
        nextSystemPersonNumber = 1
        micSeenPrimarySpeaker = false
        nextMicVoiceNumber = 2
        streamingASRConsecutiveFailures = 0
        diarizerConsecutiveFailures = 0
    }
}

private struct RenderedTranscript {
    let text: String
    let entryCount: Int
    let sources: Set<AudioSide>
    let entries: [TranscriptEntry]
}

private extension Duration {
    var secondsValue: Double {
        let components = components
        return Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }
}

// TranscriptEntry + EchoSuppressionContext live in EchoSuppressionContext.swift —
// both the streaming pipeline (this actor) and the final-render pass need them.

enum TranscriptionError: LocalizedError {
    case modelsNotLoaded
    case streamingTranscriptionDegraded

    static func userFacingDescription(for error: Error) -> String {
        if let transcriptionError = error as? TranscriptionError {
            return transcriptionError.localizedDescription
        }

        let description = error.localizedDescription
        if isCoreMLPredictionFailure(description) {
            return TranscriptionError.streamingTranscriptionDegraded.localizedDescription
        }
        return description
    }

    var errorDescription: String? {
        switch self {
        case .modelsNotLoaded:
            return "Transcription models have not been downloaded yet."
        case .streamingTranscriptionDegraded:
            return "Live transcription hit repeated model errors. Recording will continue, but the transcript may be incomplete."
        }
    }

    private static func isCoreMLPredictionFailure(_ description: String) -> Bool {
        let lowercased = description.lowercased()
        return lowercased.contains("ml program") && lowercased.contains("prediction")
    }
}

/// A single voice enrollment, handed to the transcription service at session start
/// so the diarizer can label matching voices by name instead of "Person N" / "You".
struct EnrollmentClip: Sendable {
    let name: String
    let side: AudioSide
    let samples: [Float]
    let sampleRate: Double
}
