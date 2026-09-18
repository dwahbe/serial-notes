# CLAUDE.md

Serial Notes — a menu-bar-only macOS app that captures meeting audio, transcribes + summarizes locally, and exports Markdown. Product context: `README.md`. Design decisions (Liquid Glass, layout, typography, icons): **[DESIGN.md](DESIGN.md)** — don't re-litigate them here.

**Repo facts.** Public, MIT (github.com/dwahbe/serial-notes) — treat every commit, comment, issue, and PR as publishable; secrets live only in GitHub Secrets, never the repo. Bundle ID `com.serialnotes.app` (dev builds: `…app.dev`). Requires **Xcode 26+, macOS 26+, Swift tools 6.2**; target macOS 26 APIs freely (no back-compat). `AGENTS.md` is a symlink to this file — edit `CLAUDE.md` only.

**What belongs here:** rules and pointers — things you'd still get wrong after reading the relevant file and its tests. Measurements, design history, and implementation walkthroughs go in code comments, tests, or a topic doc ([DESIGN.md](DESIGN.md), [RELEASING.md](RELEASING.md), [NOTION.md](NOTION.md), [site/CLAUDE.md](site/CLAUDE.md)).

## Build & Run

```bash
./scripts/run.sh          # build + wrap .app + launch (dev loop)
./scripts/build-app.sh    # build + wrap only (no launch)
swift test                # unit tests (SwiftPM — no .app needed)
```

- **Never `swift run`, never press Run in Xcode.** Both produce a raw binary (Xcode's lands in DerivedData under the *same* bundle ID → duplicate menu-bar icons + frozen traced processes), and LaunchServices-gated APIs (Login Items, URL schemes, notifications, bundle-ID-tied TCC) crash a raw binary on first use (`bundleProxyForCurrentProcess is nil`). The scripts wrap into `.build/SerialNotes.app`, ad-hoc sign + entitle, and `lsregister`. Xcode is an editor only; `run.sh` purges any DerivedData build it finds.
- **Dev flavor.** With ad-hoc signing (`SIGN_IDENTITY=="-"`, the default), `build-app.sh` stamps a `.dev` bundle ID + "Serial Notes (Dev)" name so a local build runs beside a production install with separate TCC + UserDefaults (`Bundle.isDevBuild` → "DEV" menu-bar tag). **Not** isolated: voice profiles + storage dir (fixed absolute paths). **Dev builds never self-update** — they read the production appcast, so an accepted update would overwrite `.build/SerialNotes.app` with the production build.
- **`run.sh` kill scoping.** Every kill is anchored to a `$ROOT`-absolute path — **never** the bare `SerialNotes` name or the `Contents/MacOS/SerialNotes` suffix, which a downloaded production app shares. "Stop/kill the local app" always means this dev build.

## Releases & distribution

```bash
./scripts/release.sh 0.2.0   # validate clean tree + smoke-build + tag + push → CI publishes
```

Pushing a `vX.Y.Z` tag triggers `.github/workflows/release.yml` (build → sign → notarize → publish → commit the appcast) — **never publish locally**; build/notarize locally only to test. `release.sh` refuses to tag if HEAD == the last tag's commit: `CFBundleVersion` is the commit count and Sparkle upgrades by it. Everything else — versioning, DMG, signing order, Sparkle + the appcast counting proxy, install location, release-notes house style, CI secrets — is in **[RELEASING.md](RELEASING.md)**.

## Project map

```
scripts/   build-app.sh  run.sh  release.sh  make-dmg.sh  update_appcast.py
icon/      AppIcon.svg  make-icon.sh  DMGBackground.tiff  make-dmg-background.sh
Sources/SerialNotes/        SwiftUI app target (one type per file; names map to roles)
Sources/SystemAudioTap/     ObjC module wrapping the CoreAudio process-tap API
Tests/AudioPipelineTests/   swift test suites (no .app needed)
Vendor/                     patched third-party packages (see Conventions)
site/                       Astro marketing site — see site/CLAUDE.md
```

Non-obvious homes:

- `SerialNotesApp.swift` — entry point: scenes, the Sparkle `UpdaterController`, launch-time model download + first-run guide, finalization drain on quit.
- `EchoSuppressionContext.swift` — `TranscriptEntry`, streaming echo suppression, **and** the final-pass `CrossChannelEchoFilter` / mic-label collapse.
- `TranscriptRewriter.swift` — per-utterance punctuation, and the shared `withTimeout` helper.
- `MeetingAudioProcessReader.swift` — the one CoreAudio per-process reader both meeting monitors share.
- `BrandMark.swift` — brand glyph + menu-bar icons; its geometry must stay in lockstep with `site/public/favicon.svg` (canonical) and `icon/AppIcon.svg`.
- `MeetingStartDetector` / `CallEndStateMachine` — pure reducers with dedicated test suites; read those for exact state semantics.
- `ManualNotes*` — the owned notepad (store, settings, floating panel, view, `ManualNotesMarkdownEditor`). See **Manual notes**.
- `Notion*` — `NotionConnection` (UI model + `NotionSending` conformer), `NotionAPIClient`, `NotionCredentialStore`, `NotionOAuthFlow`, `NotionSending.swift` (exporter seam). See **[NOTION.md](NOTION.md)**.

**Tests:** `swift test`. Gated suites: `SERIAL_AUDIO_INTEGRATION_TEST=1` (system-audio IOProc end-to-end — TCC denies aggregate-device creation to a non-bundled binary) and `SERIAL_FM_TEST=1` (Foundation Models smoke + request shape).

**Measure changes on real recordings, not synthetic text.** Manual harnesses, not CI:
- `MeetingReplayTests` (`SERIAL_REPLAY=1`, `SERIAL_REPLAY_MANIFEST`, `SERIAL_REPLAY_OUT`) — replays a session's `mic.wav` + `system.wav` through the production `TranscriptionService` into a scratch folder (sources symlinked, never written). ~3.5 min per 10-minute session. `SERIAL_DEBUG_DUMP_IDENTITY=1` (debug builds) also writes `debug-identity.json` for the lab below.
- `SpeakerAttributionLabTests` (`SERIAL_ATTRIBUTION_LAB=1`, `SERIAL_LAB_RUN`, optional `SERIAL_LAB_FIXTURES`) — re-runs the production speaker pass over those dumps without ASR, ~30s per hour of audio; its header holds the current baseline. `SpeakerCountGuardTests` (`SERIAL_LAB_GROUP_WAVS`) reports final speakers for group-call `system.wav`s.
- `SummaryBenchTests` (`SERIAL_SUMMARY_BENCH=1`, `SERIAL_BENCH_TRANSCRIPT`, optional `SERIAL_BENCH_PAIRS` of `tokens:seconds`, `SERIAL_BENCH_OUT`) — the summary stage alone over a finished `transcript.md`; how the request budget gets tuned.
- Recordings, fixtures, and every harness output (the bench report contains the summaries) are personal data — keep them outside the repo.

## Architecture

SwiftUI + `@Observable` (Swift 6 concurrency); all UI types are `@MainActor`. `RecordingState` owns the capture + transcription seams (`AudioCapturing`, `TranscriptionSessionManaging` — production `AudioCaptureService`/`TranscriptionService`, fakes in `RecordingStateLifecycleTests`) and drives the UI.

**Back-to-back recordings (capture-first overlap).** Record starts capture at the press even while the previous meeting finalizes; Stop takes effect at the press (`stopDate` = the transcript's end) whatever finalization is doing. Per-session state lives on `RecordingSession`; `AudioFeedPipeline` buffers per-side ordered streams and replays them once the transcription actor frees up (`attachTranscription`), reporting `StreamingCoverage` — an incomplete stream never ships as a complete transcript. **`TranscriptionService` holds one session at a time**: finalizations serialize, and every late callback (capture/transcription errors, phase updates) is scoped by session id. Post-meeting side effects (naming banner, exports, capture warnings) **defer while a successor records** and drop at quit. Quit is bounded on a session's *own* attach work, never on a predecessor's finalization (which drains fully); a quit that begins mid-wait flips in-flight finalizations to the bounded path via `awaitAttachOrQuitBegins`.

**Audio capture**
- `AudioCaptureService` tries the CoreAudio process tap first (`SystemAudioTap`), falls back to ScreenCaptureKit on any failure.
- **System audio = raw HAL IOProc, never AVAudioEngine.** AUHAL on a tap-aggregate device delivers **zero buffers silently** (engine running, callback never fires). The mic stays on AVAudioEngine — it's a regular input device.
- **The aggregate needs the default output device as its clock master** (`SystemAudioTap.m`: main sub-device + sole sub-device-list entry, tap as sub-tap). A tap-only aggregate has no clock, so its IOProc never fires.

**Transcription** — [FluidAudio](https://github.com/FluidInference/FluidAudio) Parakeet streaming ASR + LS-EEND diarizer, on-device (models in `~/Library/Application Support/FluidAudio/Models/`, downloaded from `SerialNotesApp.init`; `RecordingState.start()` re-awaits the idempotent download). A second, high-accuracy ASR pass at `endSession` re-transcribes the WAVs. `FinalTranscriptSegmenter` keeps segments short on purpose — they drive speaker attribution — so **don't widen its gap threshold** to fix fragmented rendering; `TranscriptTurnMerger` merges same-speaker blocks at render time instead.
- **Punctuation** (`TranscriptRewriter`, per finalized EOU, detached): `FoundationModelsRewriter` uses **plain-text responses + greedy sampling, not `@Generable`** — structured output echoes copy-edit tasks verbatim, which passes the word guard and silently disables punctuation. 2s timeout; a **word-equality guard** rejects any rewrite that changed a word. `HeuristicRewriter` when Apple Intelligence is off. `endSession` bounds the rewrite drain at 5s, then cancels stragglers.
- **FM sessions overflow their context if reused** — the rewriter and summarizer create a fresh session per request.
- **Never bound an FM call with a task group; always cancel what you abandon.** `withTimeout` and `drainRewriteTasks` go through `awaitOrTimeout` (the resume-once gate in `AudioFeedPipeline.swift`); `withTimeout` cancels the operation on timeout, audio-pipeline callers don't. Rationale is at `withTimeout` and `drainRewriteTasks`; `FinalizationDeadlineTests` pins it (a task-group drain hangs it rather than failing it).
- **Summary + action items** — `TranscriptSummarizer` → `SummaryPipeline` over the injected `SummaryLanguageModel` seam (`SummaryPipelineTests` scripts it). Built at session start if either toggle is on, prewarmed while recording, run once in `endSession()` after the transcript is on disk; the splice inserts `## Summary` + `## Action items` atomically and idempotently per section. The measurements behind these rules are in `SummaryPipeline.swift` — re-run `SummaryBenchTests` on real transcripts before changing any of them:
  - **No heuristic fallback.** The factory returns `nil` when Apple Intelligence is off; a fabricated summary is worse than none.
  - **Every request caps at `defaultRequestInputTokens` (3,000) whatever `contextSize` reports. Smaller is not safer** — per-request overhead dominates, so small chunks are slower *and* drop action items. Requests run one at a time.
  - **Refusals recover as plain text:** `@Generable` requests on ordinary conversation refuse deterministically; plain text with `.permissiveContentTransformations` succeeds (parsed by `PlainTextModelOutput`). Timeout, context overflow, or a second refusal → split the span in half (depth 2); other failures → one retry. The 25s deadline is headroom for slow machines, not a working limit.
  - **No action-candidate ceiling** — candidates consolidate in transcript order so a later cancellation wins; the 12-item cap applies only after consolidation.
  - **A failed request is not an empty result** (`ModelRequestOutcome`). A section ships complete, **partial** (≤15% unprocessed, with a visible note), or omitted — never claim "no action items" about a meeting that wasn't fully read. `SummaryDiagnostics` in `session.json` is metadata only, never text.
- **Summary cutoff:** a `.callEndedAuto` stop passes `MeetingCallEndContext.inactiveAt` into `TranscriptFormatter.summaryInput(from:cutoff:)`, which drops later entries from the *summary input only* (keeps post-call hallway audio out); they stay in the transcript. Other stop reasons pass `nil`.
- **Direct send (`MeetingExporter`)** — opt-in `ExportSettings` (default off): Apple Notes via in-process `NSAppleScript` (apple-events entitlement + one-time Automation prompt) and Bear via `bear://x-callback-url`. Targets snapshot into `StopContext` at `requestStop` and run on the deferred post-meeting queue — fire-and-forget (the first Notes send blocks on TCC) and deferred (Bear would activate mid-meeting). Best-effort: failures `NSLog` and continue; `transcript.md` on disk is the source of truth.
- **Notion** — the third `ExportTarget` and the only one over the network (opt-in). Rides the same queue through the injected `NotionSending` seam (`RecordingState.notionSender`), since the static exporter can't hold connection state. `StopContext` snapshots destination identity, **never tokens**; availability = connected, not installed. Everything else: **[NOTION.md](NOTION.md)**.

**Manual notes**
- **Owned notepad.** Non-empty notes splice into `transcript.md` as `## Notes` above Summary / Action items (`TranscriptFormatter.topSections`), *after* `summaryInput` is read — notes never feed the summary. It adds a user-authored section and never edits the AI transcript. The section ends with an invisible sentinel (`manualNotesEndMarker`) so entry-grammar parsers (`parseEntries`, `relabelSpeaker`) treat pasted transcript-like text as prose; exports strip it, and a missing sentinel degrades to plain scanning.
- **Floating `NSPanel`, not a `Window` scene** (`ManualNotesWindowController`, like `MeetingBannerController`) — a scene would be stranded off a fullscreen meeting's Space.
- **Shortcut** (default ⌃⌘N, `KeyboardShortcuts.Name.toggleNotepad`) is **recording-scoped**: registered at the notes bind in `start()`, released at the stop press, so outside a session the combo passes through to other apps. UI hints read `ManualNotesWindowController.shortcutDisplay`, never a hardcoded combo.
- **Draft lifecycle** (`ManualNotesStore`): in-memory `text` is the source of truth; the `.manual-notes.md` sidecar is crash safety only, on an ordered off-main disk chain (storage may be a synced vault — never block typing on disk). The stop press snapshots the draft into a `ManualNotesSnapshot` that travels with its session, freeing the slot for a back-to-back recording. A failed splice keeps the draft for recovery and never surfaces its error in a successor's notepad — see `completeSnapshotWrite`.
- **Editor** (`ManualNotesMarkdownEditor`, TextKit 1): read its load-bearing comments and `ManualNotesMarkdownEditorTests` before changing anything. Inline grammar lives once in `MarkdownInlineParser` (shared with the HTML export) and list depth in `TranscriptFormatter.listIndentLevel` — extend those, never add a parallel loop or regex. **Selection changes must never mutate text storage synchronously** — on macOS 26 that can blank the selected lines.

**Voice & identity**
- **Enrollment:** `VoiceProfileStore` keeps `<uuid>.json` + `.wav` (+ derived `.embedding`) under `~/Library/Application Support/SerialNotes/voices/`; `RecordingState` primes each diarizer with the clips at session start.
- **Mic label lockstep:** `micDisplayName` (`IdentitySettings.yourName`, or `You`) must agree at three sites — the streaming default (`labelForSpeaker`), the `.you` diarizer enrollment label, and `CrossChannelEchoFilter.normalizeMicLabels`.
- **Offline speaker pass** (`OfflineSpeakerIdentifier` → `SpeakerReattribution`, voice check in `VoiceVerification.swift`): at `endSession` it re-diarizes `system.wav` and relabels the final entries; streaming labels survive only when it can't run. **Both failure modes are bugs — one person split across labels, and a brief distinct voice folded into someone else.** Thresholds and their rationale live in those files; re-run `SpeakerAttributionLabTests` against its baseline before changing any rule. Things that look like fixes and aren't:
  - Restoring FluidAudio defaults: `minSegmentDurationSeconds` stays 0 (the 1s default drops every "yeah"), clustering stays over-segmented (`overSegmentationConfig`, min 2 / max 6 speakers) then merged.
  - Counting `qualityScore` 0 spans as evidence — they never attribute an entry, probe, go into a naming clip, or size a cluster.
  - A speech-seconds floor for small clusters — it absorbs real brief participants. `smallClusterFate` decides them.
  - A hand-rolled `AVAudioConverter` for the voice check (flipped verdicts — use FluidAudio's `AudioConverter`), or widening/repeating the region to rescue `.undecided` (doesn't work). An error is `.undecided`, never an answer.
  - Folding a voice the check hears as different from every speaker into one of them — it goes to `Unknown speaker N`.
- **Post-meeting naming:** unnamed speakers get a `speakers.json` sidecar; their clips are quarantined in app-support `pending-speakers/`, **never the user's storage folder**. `MeetingSessionsStore` names in the order profile upsert → idempotent relabel → sidecar update → clip reap, so a retry never strands the user. Relabel is whole-word and scoped above the first entry ("Person 1" never clobbers "Person 10").

**Meeting detection**
- **Edge-triggered start.** `MeetingInputCaptureMonitor` reports which known apps are capturing input; the `MeetingStartDetector` reducer prompts only when one **freshly starts** and sustains it past a debounce, so an idle app warm-holding the mic never prompts and anything capturing at monitor start is baseline. **No focus-order fallback** — it was the original false-positive source. **Never re-add a session gate to `shouldMonitorInput`**: the monitor must observe through recording + finalization, or back-to-back meetings never prompt. Only prompt *surfacing* is gated; a candidate maturing mid-recording surfaces at the stop press, and only against live capture state (a monitor restart carries it over via `init(resumingFrom:)`).
- **Reliability:** CoreAudio per-process notifications drop for some apps (notably Zoom) — keep both polling safety nets. A failed `readProcessObjectList()` **preserves the last-known set**, never reports "nothing capturing". The banner's auto-dismiss goes through `dismiss()` (releases the reducer lock), not `hide()`. Timer durations live on the reducers; the service reads them.
- **Auto-end:** only a recording started from the prompt (lock consumed into `pendingAssociationBundleID` at start) attaches `MeetingAudioActivityMonitor` — **manual recordings never auto-stop**. "Keep Recording" suppresses per-recording (`CallEndStateMachine`), distinct from the start detector's per-episode suppression. Toggle: `MeetingSettings.autoStopAfterCallEnds` (default on).
- **Prompt surface:** `MeetingBannerController`, a `.statusBar`-level `NSPanel` with `canJoinAllSpaces + fullScreenAuxiliary`. The end-call prompt has no countdown, only "Keep Recording", and never dismisses on a timer.

**App shell**
- **Single-instance guard** (`SingleInstanceGuard`; pure `decide(…)` + tests; phases in its header): liveness via `kill(pid, 0)`, never `isTerminated` alone; waits **sleep, never pump the run loop**; **never `forceTerminate()`** — quit must drain finalization; **dev builds skip the guard** (`run.sh` owns them). `moveIfNeeded` confirms downgrades and installs stage-then-swap.
- **Activation policy.** An `.accessory` app for its whole lifetime — **nothing ever flips to `.regular`**. Surface every window and modal with `NSApp.activate()` + `orderFrontRegardless()` via `WindowBringToFront` (`keepFrontOnReactivate:` for windows that must re-front after a permission prompt or System Settings round trip). Update alerts need `NSApp.activate()` first too; `UpdaterController` builds `SPUUpdater` + `QuietUserDriver` by hand because the standard wrapper can't replace the "no update found" alert.
- **First-run guide** (`OnboardingFlowView`): calls `markShown()` in its own `.onAppear` (a failed open retries next launch) and owns `suspendDetection()`/`resumeDetection()` for its lifetime.
- **System-audio permission** (`SystemAudioPermission.swift`): no public status API, so it reads the private `TCCAccessPreflight` (`kTCCServiceAudioCapture`). Building a tap doesn't prompt — only a running IOProc does (`triggerSystemAudioPrompt()`). TCC caches status per process, so the app that fired the prompt can't see the grant: the guide shows the ✓ optimistically and the real value is read next launch.

## Conventions

- **CoreML inference must never dispatch to the GPU.** Every FluidAudio model load routes through `ModelComputePolicy` (CPU+ANE; hidden `inference.allowGPU` defaults key for A/B). Never use a FluidAudio default config — `MLModelConfiguration()` means `.all`, and upstream nil-defaults resolve to it too; sustained GPU inference on macOS 26.5.x caused system-wide GPU fault storms that corrupted rendering in other apps mid-meeting. `ComputePolicyGuardTests` sweeps for call sites that drop the policy.
- **Networking is minimal — everything runs locally.** Four exceptions; a fifth needs justification: FluidAudio model downloads (Hugging Face), Apple Foundation Models' own system channels, Sparkle update checks (the `serialnotes.app/appcast.xml` proxy + GitHub archives; stock request only — see [RELEASING.md](RELEASING.md)), and the opt-in Notion export (see [NOTION.md](NOTION.md)).
- **Release builds compile against the macOS 26 SDK** (CI's Xcode is 26.6). Any 27-SDK-only symbol goes behind `#if canImport(FoundationModels, _version: 2.0)` — `#available` alone doesn't compile there. Verify with `swift build --build-system native --sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk --scratch-path <tmp> --product SerialNotes -Xswiftc -plugin-path -Xswiftc /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins` (the default build engine silently ignores `--sdk`).
- **A SwiftPM dependency that ships resources must be vendored with a patched bundle accessor** (`Vendor/KeyboardShortcuts/VENDORED.md`). Stock `Bundle.module` never checks `Contents/Resources/`, so it works on dev machines and crashes on users' (the v0.2.3/v0.2.4 Settings crash). `build-app.sh` refuses to wrap a bundle from a package not on its patched allowlist.
- **Transcript post-processing splits by scope.** Per-utterance mutations go in `TranscriptionService`'s EOU handlers (the 3s `flushOldEntries` delay gives detached rewrites time to land — don't add a separate per-entry pass). Whole-transcript passes go in `endSession()` after the file is finalized, mirroring `spliceTopSections`: read back, mutate, write atomically.
- **Anything that opens the mic outside a recording** (`VoiceEnrollmentRecorder`, the onboarding guide) must bracket it with `MeetingDetectionService.suspendDetection()` / `resumeDetection()`, or it false-fires the meeting banner.
- **Programmatic stops go through `RecordingState.stop(reason:)`** (or `stopAndWait(reason:)`) with a `RecordingStopReason` — never bare `stop()`. Summary-cutoff logic flows through `RecordingStopReason.summaryCutoffDate`, not state-machine internals.
- **Adding a meeting app = one row** in `MeetingDetectionService.knownMeetingApps`; both monitors read it — no parallel switch. New prompts extend `MeetingBannerController`; don't add `UNUserNotificationCenter` flows without working through Focus/DND + notification-permission UX.
- **Session output:** timestamped dirs with `system.wav` + `mic.wav` (mono float32), a streaming `transcript.md`, and `session.json` (`stopReason`, summary cutoff, diagnostics). **WAVs are always written** — the second pass, summary, and clip extraction read them — then deleted at the end of `endSession` unless `StorageSettings.saveAudioFiles` is on.
- `Info.plist` + `SerialNotes.entitlements` are **real files** applied by `build-app.sh` (`codesign --entitlements`, not a linker hack). The apple-events entitlement applies to dev builds too, so the Notes Automation prompt can be tested from `run.sh` (reset: `tccutil reset AppleEvents com.serialnotes.app.dev`).
- **TCC permissions are bound to the `.app` path** — a different worktree re-prompts. Expected.
- **Keep testable code `internal`** (`@testable import SerialNotes`). `private` types can't carry `@Generable` or other macro-expanded conformances — that's why FM schemas are top-level structs.
- `~/Library/Application Support/SerialNotes/voices/` holds voice profiles only — no other personal data.

## Marketing site

Astro + Tailwind v4 under `site/`, using **bun**; SwiftPM never compiles it. Dev, deploy, server routes, analytics, and the changelog page: **[site/CLAUDE.md](site/CLAUDE.md)** (loaded when working in `site/`).
