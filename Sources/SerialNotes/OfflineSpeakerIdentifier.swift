import FluidAudio
import Foundation

/// One speaker discovered by the offline diarization pass: a cluster of speech
/// segments plus a representative (L2-normalized) voice embedding to match
/// against enrolled profiles.
struct OfflineSpeakerCluster: Sendable, Equatable {
    /// The diarizer's own speaker id for this recording ("0", "1", …). Not a
    /// stable cross-meeting identity — only meaningful within one result.
    let id: String
    /// Centroid embedding, L2-normalized. Empty only if the diarizer produced
    /// no usable embedding for this speaker.
    let embedding: [Float]
    /// Speech spans in seconds from the start of the recording, sorted.
    let segments: [Span]

    struct Span: Sendable, Equatable {
        let start: Double
        let end: Double
        /// Share of this span's frames that had real cluster votes (FluidAudio's
        /// `qualityScore`). Zero means the diarizer had no evidence and fell back
        /// to its first cluster — such spans are coverage, not attribution.
        var quality: Float = 1
        var duration: Double { max(0, end - start) }
        var hasEvidence: Bool { quality > 0 }
    }

    var totalSpeechSeconds: Double { segments.reduce(0) { $0 + $1.duration } }
    /// Speech the diarizer actually attributed to this speaker. Size decisions use
    /// this, never `totalSpeechSeconds`: the no-evidence default all lands in one
    /// cluster and can make a near-empty cluster look like a real participant.
    var evidenceSeconds: Double { segments.reduce(0) { $0 + ($1.hasEvidence ? $1.duration : 0) } }
}

/// A detected speaker paired with the identity decision for it.
struct IdentifiedSpeaker: Sendable, Equatable {
    let cluster: OfflineSpeakerCluster
    let decision: SpeakerIdentityMatcher.Decision
}

/// Post-meeting speaker re-diarization, wrapping FluidAudio's
/// `OfflineDiarizerManager` (VBx clustering). Unlike the live `LSEENDDiarizer`,
/// this produces a per-speaker embedding we can score against enrolled voices —
/// the missing piece that lets `SpeakerIdentityMatcher` reject an unknown voice
/// instead of inheriting a known name.
///
/// It owns one manager and serializes access (the manager loads its own CoreML
/// models, separate from the streaming/ASR models, downloaded lazily on first
/// use). Runs entirely on-device.
actor OfflineSpeakerIdentifier {
    private let config: OfflineDiarizerConfig
    // The Sendable model bundle is cached here and reused across the meeting's
    // diarization + every enrollment clip. The non-Sendable `OfflineDiarizerManager`
    // is created per call inside `diarize(_:models:config:)`, which is `nonisolated`
    // so the manager never crosses the actor boundary (it isn't Sendable).
    private var models: OfflineDiarizerModels?
    /// A shared in-flight load prevents every profile embedding from independently
    /// downloading/compiling the same model bundle during finalization.
    private var modelLoadTask: Task<OfflineDiarizerModels, Error>?
    /// Avoid hammering a failed download once per saved profile and again for the
    /// meeting pass. A later recording may retry after this short cooldown.
    private var retryAfterModelLoadFailure: Date?
    private static let modelLoadRetryCooldown: TimeInterval = 60

    init(config: OfflineDiarizerConfig = .default) {
        self.config = config
    }

    /// Download + compile the offline models if needed. Idempotent; the first
    /// call may block on a network fetch (~tens of MB from Hugging Face).
    func prepareModels() async throws {
        _ = try await loadedModels()
    }

    /// True only after the model bundle has been loaded into memory. The app-quit
    /// path uses this to avoid turning termination into the first model download or
    /// compile opportunity.
    func hasLoadedModels() -> Bool {
        models != nil
    }

    /// Re-diarize a full recording into speaker clusters with embeddings.
    /// `url` may be any sample rate — the manager resamples to 16 kHz mono.
    func clusters(inRecordingAt url: URL) async throws -> [OfflineSpeakerCluster] {
        try Task.checkCancellation()
        let result = try await Self.diarize(url, models: loadedModels(), config: config)
        try Task.checkCancellation()
        return Self.clusters(from: result)
    }

    /// Merge bar for `speakers`: clusters at or above this centroid cosine are one
    /// speaker the diarizer over-split. Calibration on real audio: same speaker
    /// ≈ 0.96, different ≤ 0.31.
    static let defaultMergeThreshold: Float = 0.5

    /// Diarize a recording into final speakers.
    ///
    /// 1. Force an over-segmentation (`min: 2`) — default VBx clustering collapses
    ///    distinct speakers into one, especially on Bluetooth-mixed audio — and
    ///    keep segments of any length (FluidAudio drops isolated segments under
    ///    1 s by default, which is where every "yeah" and "mm-hmm" went).
    /// 2. Merge clusters at `mergeThreshold` cosine.
    /// 3. Resolve small clusters (`resolveSmallClusters`): a brief voice is either
    ///    an over-split fragment of someone else or a genuinely distinct person,
    ///    and the embedding alone can't always tell. `verifier` settles it.
    ///
    /// Returned longest-talking first.
    func speakers(
        inRecordingAt url: URL,
        maxSpeakers: Int = 6,
        mergeThreshold: Float = defaultMergeThreshold
    ) async throws -> [OfflineSpeakerCluster] {
        try Task.checkCancellation()
        let models = try await loadedModels()
        let result = try await Self.diarize(url, models: models, config: Self.overSegmentationConfig(maxSpeakers: maxSpeakers))
        try Task.checkCancellation()
        return await Self.finalSpeakers(
            from: result,
            mergeThreshold: mergeThreshold,
            verifier: SpliceVoiceVerifier(recordingURL: url, models: models)
        )
    }

    /// Diarizer settings for `speakers`: a forced over-segmentation that keeps
    /// segments of any length.
    static func overSegmentationConfig(maxSpeakers: Int) -> OfflineDiarizerConfig {
        var config = OfflineDiarizerConfig.default.withSpeakers(min: 2, max: maxSpeakers)
        config.embedding.minSegmentDurationSeconds = 0
        return config
    }

    /// Steps 2 and 3 of `speakers` over an existing diarization, longest-talking first.
    static func finalSpeakers(
        from result: DiarizationResult,
        mergeThreshold: Float = defaultMergeThreshold,
        verifier: (any VoiceVerifying)?
    ) async -> [OfflineSpeakerCluster] {
        await resolveSmallClusters(merge(clusters(from: result), threshold: mergeThreshold), verifier: verifier)
            .sorted { $0.evidenceSeconds > $1.evidenceSeconds }
    }

    /// A verifier bound to `url` and the loaded models, for per-entry checks during
    /// re-attribution. Nil when the models can't be loaded.
    func voiceVerifier(forRecordingAt url: URL) async -> SpliceVoiceVerifier? {
        guard let models = try? await loadedModels() else { return nil }
        return SpliceVoiceVerifier(recordingURL: url, models: models)
    }

    /// Clusters this small might be a fragment of someone else rather than their
    /// own speaker. A real participant who talks for longer than both limits is
    /// never second-guessed.
    static let smallClusterSeconds: Double = 30
    static let smallClusterShare: Double = 0.03
    /// At or above this cosine to the nearest large speaker, a small cluster is
    /// that speaker. Measured on real calls: same-person fragments 0.33-0.44,
    /// injected distinct voices -0.03 to 0.14 — but distinct participants of one
    /// call have also measured 0.15-0.35, so the band between the two bars is
    /// ambiguous and the voice check decides it.
    static let sameVoiceCosine: Float = 0.4
    /// Below this cosine the embedding itself says "different voice".
    static let differentVoiceCosine: Float = 0.2
    /// In the ambiguous band, a cluster stays apart only when at least this many
    /// probes say "different" and none says "same". Over-split fragments are
    /// one person's atypical speech (laughter, a raised voice, crosstalk), which
    /// the check called "different" on one probe in six; it called a distinct
    /// voice "same" on one probe in ten.
    static let ambiguousBandDistinctVerdicts = 2
    static let verificationProbes = 3
    static let minProbeSeconds = 0.8

    enum SmallClusterFate: Equatable {
        /// Fold into the nearest large speaker.
        case merge
        /// A distinct voice: keep as its own speaker.
        case keep
        /// Unresolvable: drop the cluster and resolve its entries one by one.
        case drop
    }

    /// Decide a small cluster from its cosine to the nearest large speaker and the
    /// voice-check verdicts on its probes.
    static func smallClusterFate(cosine: Float, same: Int, different: Int) -> SmallClusterFate {
        if cosine >= sameVoiceCosine { return .merge }
        if cosine >= differentVoiceCosine {
            return different >= ambiguousBandDistinctVerdicts && same == 0 ? .keep : .merge
        }
        if same > different { return .merge }
        return different > 0 ? .keep : .drop
    }

    /// Whether `cluster` is under either small-cluster limit, given the
    /// evidence-backed speech of every cluster in the recording.
    static func isSmallCluster(_ cluster: OfflineSpeakerCluster, evidenceSeconds total: Double) -> Bool {
        cluster.evidenceSeconds < smallClusterSeconds || cluster.evidenceSeconds < smallClusterShare * total
    }

    /// Decide each small cluster's fate against the large ones: probe up to
    /// `verificationProbes` of its longest evidence spans with `verifier` (unless
    /// the embedding alone settles it) and apply `smallClusterFate`.
    ///
    /// A voice becomes its own speaker only when the verifier says it is
    /// different; a dissimilar cluster nobody could verify is dropped rather than
    /// guessed into someone else. With no large cluster to compare against, every
    /// cluster stands.
    static func resolveSmallClusters(
        _ clusters: [OfflineSpeakerCluster],
        verifier: (any VoiceVerifying)?
    ) async -> [OfflineSpeakerCluster] {
        let total = clusters.reduce(0) { $0 + $1.evidenceSeconds }
        var large = clusters.filter { !isSmallCluster($0, evidenceSeconds: total) }
        let small = clusters
            .filter { isSmallCluster($0, evidenceSeconds: total) }
            .sorted { $0.evidenceSeconds > $1.evidenceSeconds }
        guard !large.isEmpty else { return clusters }

        var distinct: [OfflineSpeakerCluster] = []
        for cluster in small {
            guard !Task.isCancelled else { break }
            let ranked = large.indices
                .map { ($0, SpeakerIdentityMatcher.cosineSimilarity(cluster.embedding, large[$0].embedding)) }
                .sorted { $0.1 > $1.1 }
            guard let (nearest, cosine) = ranked.first else { continue }

            var same = 0
            var different = 0
            if cosine < sameVoiceCosine, let verifier {
                let probes = cluster.segments
                    .filter { $0.hasEvidence && $0.duration >= minProbeSeconds }
                    .sorted { $0.duration > $1.duration }
                    .prefix(verificationProbes)
                for probe in probes {
                    switch await verifier.verdict(for: probe, reference: large[nearest].segments) {
                    case .same: same += 1
                    case .different: different += 1
                    case .undecided: break
                    }
                }
            }

            switch smallClusterFate(cosine: cosine, same: same, different: different) {
            case .merge: large[nearest] = combine(large[nearest], cluster)
            case .keep: distinct.append(cluster)
            case .drop: break
            }
        }
        return large + distinct
    }

    /// The full identity pass: diarize the recording into final speakers, then match
    /// each against the enrolled `candidates` with a confidence-gated cosine decision
    /// (auto-name / suggest / anonymous). An empty `candidates` list leaves every
    /// speaker anonymous. `matcher` carries the thresholds (defaults to calibrated).
    func identifySpeakers(
        inRecordingAt url: URL,
        candidates: [SpeakerIdentityMatcher.Candidate],
        matcher: SpeakerIdentityMatcher = SpeakerIdentityMatcher()
    ) async throws -> [IdentifiedSpeaker] {
        try Task.checkCancellation()
        return try await speakers(inRecordingAt: url).map {
            IdentifiedSpeaker(cluster: $0, decision: matcher.match($0.embedding, against: candidates))
        }
    }

    /// A single representative embedding for an enrollment clip, taken from its
    /// dominant (longest-talking) speaker. Returns nil if no speech was found —
    /// e.g. a clip shorter than the diarizer's segmentation window. Used to turn
    /// a saved `.other` voice profile into something matchable.
    func enrollmentEmbedding(forClipAt url: URL) async throws -> [Float]? {
        try Task.checkCancellation()
        let result = try await Self.diarize(url, models: loadedModels(), config: config)
        try Task.checkCancellation()
        return Self.clusters(from: result)
            .max(by: { $0.evidenceSeconds < $1.evidenceSeconds })
            .flatMap { $0.embedding.isEmpty ? nil : $0.embedding }
    }

    /// Lazily load + cache the Sendable model bundle.
    private func loadedModels() async throws -> OfflineDiarizerModels {
        try Task.checkCancellation()
        if let models { return models }
        if let retryAfterModelLoadFailure, Date() < retryAfterModelLoadFailure {
            throw OfflineDiarizationError.modelNotLoaded("offline-diarizer (retry deferred after a recent load failure)")
        }

        let task: Task<OfflineDiarizerModels, Error>
        if let modelLoadTask {
            task = modelLoadTask
        } else {
            // A nil configuration means GPU-capable .all upstream, so the
            // policy configuration is passed explicitly (honored as of
            // FluidAudio 0.15.5 — the old fork around the ignored parameter
            // is gone); the fbank front-end stays cpuOnly inside upstream's
            // loader.
            let newTask = Task {
                try await OfflineDiarizerModels.load(configuration: ModelComputePolicy.configuration())
            }
            modelLoadTask = newTask
            task = newTask
        }

        do {
            let loaded = try await task.value
            try Task.checkCancellation()
            models = loaded
            modelLoadTask = nil
            retryAfterModelLoadFailure = nil
            return loaded
        } catch {
            modelLoadTask = nil
            retryAfterModelLoadFailure = Date().addingTimeInterval(Self.modelLoadRetryCooldown)
            throw error
        }
    }

    /// Runs one diarization. `nonisolated` and taking only Sendable arguments, so
    /// the non-Sendable manager lives entirely within this call and never escapes
    /// to the actor.
    private nonisolated static func diarize(
        _ url: URL,
        models: OfflineDiarizerModels,
        config: OfflineDiarizerConfig
    ) async throws -> DiarizationResult {
        try Task.checkCancellation()
        let manager = OfflineDiarizerManager(config: config)
        manager.initialize(models: models)
        let result = try await manager.process(url)
        try Task.checkCancellation()
        return result
    }

    /// Group a diarization result's segments by speaker and pair each speaker
    /// with its centroid embedding. Pure + side-effect-free so it can be unit
    /// tested without loading models.
    static func clusters(from result: DiarizationResult) -> [OfflineSpeakerCluster] {
        var spansBySpeaker: [String: [OfflineSpeakerCluster.Span]] = [:]
        // Fallback embedding (the first segment's) only used if the pipeline
        // didn't publish a centroid for this speaker — it normally does.
        var fallbackEmbedding: [String: [Float]] = [:]

        for segment in result.segments {
            let span = OfflineSpeakerCluster.Span(
                start: Double(segment.startTimeSeconds),
                end: Double(segment.endTimeSeconds),
                quality: segment.qualityScore
            )
            spansBySpeaker[segment.speakerId, default: []].append(span)
            if fallbackEmbedding[segment.speakerId] == nil, !segment.embedding.isEmpty {
                fallbackEmbedding[segment.speakerId] = segment.embedding
            }
        }

        return spansBySpeaker
            .map { id, spans in
                OfflineSpeakerCluster(
                    id: id,
                    embedding: result.speakerDatabase?[id] ?? fallbackEmbedding[id] ?? [],
                    segments: spans.sorted { $0.start < $1.start }
                )
            }
            .sorted { $0.id < $1.id }
    }

    /// Agglomeratively merge clusters whose centroids meet or exceed `threshold` cosine,
    /// combining their segments and duration-weighting their embeddings — collapses
    /// one speaker the diarizer over-split into fragments back into a single speaker.
    /// Pure + side-effect-free for unit testing.
    static func merge(_ clusters: [OfflineSpeakerCluster], threshold: Float) -> [OfflineSpeakerCluster] {
        var groups = clusters
        while groups.count > 1 {
            var best: (i: Int, j: Int, sim: Float)?
            for i in 0..<groups.count {
                for j in (i + 1)..<groups.count {
                    let sim = SpeakerIdentityMatcher.cosineSimilarity(groups[i].embedding, groups[j].embedding)
                    if sim >= threshold, best == nil || sim > best!.sim { best = (i, j, sim) }
                }
            }
            guard let b = best else { break }
            groups[b.i] = combine(groups[b.i], groups[b.j])
            groups.remove(at: b.j)
        }
        return groups
    }

    /// Combine two clusters: union of segments (time-sorted), centroid weighted by
    /// evidence-backed speech and re-normalized. Keeps the first cluster's id.
    private static func combine(_ a: OfflineSpeakerCluster, _ b: OfflineSpeakerCluster) -> OfflineSpeakerCluster {
        let wa = Float(max(a.evidenceSeconds, 0.001))
        let wb = Float(max(b.evidenceSeconds, 0.001))
        let dim = max(a.embedding.count, b.embedding.count)
        var emb = [Float](repeating: 0, count: dim)
        for k in 0..<dim {
            let av = k < a.embedding.count ? a.embedding[k] : 0
            let bv = k < b.embedding.count ? b.embedding[k] : 0
            emb[k] = (av * wa + bv * wb) / (wa + wb)
        }
        let norm = max(emb.reduce(0) { $0 + $1 * $1 }.squareRoot(), 1e-9)
        emb = emb.map { $0 / norm }
        let segments = (a.segments + b.segments).sorted { $0.start < $1.start }
        return OfflineSpeakerCluster(id: a.id, embedding: emb, segments: segments)
    }
}
