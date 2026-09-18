import Foundation
import Testing
import os

@testable import SerialNotes

/// Regressions for the two finalization waits that were structurally incapable
/// of enforcing their own deadline.
///
/// Both `withTimeout` and `TranscriptionService.drainRewriteTasks` used to race
/// their work against a sleeper inside a task group. A task group does not
/// return until *every* child completes, so `cancelAll()` bought nothing against
/// a child that ignores cancellation — and Apple's on-device inference is such a
/// child. The drain was worse: its timeout branch is what resumes the very
/// continuation the other child parks on, so the two waited on each other.
///
/// Every test here is written so that a *failure* cannot hang the test process:
/// the wedged operation is released from an independent `defer`, and each
/// assertion runs after the gate has already returned.
@Suite("Finalization deadlines")
struct FinalizationDeadlineTests {

    /// A gate that only opens when the test says so. Nothing about it responds
    /// to task cancellation — that is the whole point, since a stalled
    /// `LanguageModelSession.respond` does not either.
    private final class ManualGate: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private let opened = OSAllocatedUnfairLock(initialState: false)

        /// Blocks on a cooperative-pool-safe thread until `open()` is called.
        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                // A detached *thread*, not a Task: a Task would observe
                // cancellation and could mask the very behavior under test.
                Thread.detachNewThread { [semaphore] in
                    semaphore.wait()
                    continuation.resume()
                }
            }
        }

        func open() {
            // Idempotent — `defer`-based cleanup may double-call after the test
            // body has already opened it.
            let wasOpen = opened.withLock { was in
                let previous = was
                was = true
                return previous
            }
            if !wasOpen { semaphore.signal() }
        }
    }

    // MARK: withTimeout

    @Test("withTimeout returns at its deadline even when the operation ignores cancellation")
    func withTimeoutBoundsAnUncancellableOperation() async {
        let gate = ManualGate()
        // Independent cleanup: releases the wedged thread whatever the outcome,
        // so a regression fails the test instead of hanging the suite.
        defer { gate.open() }

        let start = ContinuousClock.now
        var threwTimeout = false
        do {
            _ = try await withTimeout(.milliseconds(300)) {
                await gate.wait()
                return "never reaches the caller"
            }
        } catch is TimeoutError {
            threwTimeout = true
        } catch {
            Issue.record("expected TimeoutError, got \(error)")
        }
        let elapsed = start.duration(to: .now)

        #expect(threwTimeout)
        // Generous upper bound: this asserts "bounded", not a latency target.
        #expect(elapsed < .seconds(3), "withTimeout waited \(elapsed) for a 300ms deadline")
    }

    @Test("withTimeout cancels the operation when the deadline wins")
    func withTimeoutCancelsTheAbandonedOperation() async {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        do {
            _ = try await withTimeout(.milliseconds(200)) { () async throws -> Int in
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    cancelled.withLock { $0 = true }
                    throw error
                }
                return 1
            }
            Issue.record("expected a timeout")
        } catch {}
        // Cancellation is requested at the deadline; give the task a moment to see it.
        for _ in 0..<50 where !cancelled.withLock({ $0 }) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(cancelled.withLock { $0 }, "a timed-out model request must be cancelled, not left running")
    }

    @Test("awaitOrTimeout leaves the operation running unless asked to cancel it")
    func awaitOrTimeoutDefaultKeepsTheOperation() async {
        let finished = OSAllocatedUnfairLock(initialState: false)
        let value: Int? = await awaitOrTimeout(.milliseconds(100)) {
            try? await Task.sleep(for: .milliseconds(400))
            finished.withLock { $0 = !Task.isCancelled }
            return 1
        }
        #expect(value == nil)
        try? await Task.sleep(for: .milliseconds(600))
        // Audio-pipeline callers rely on the abandoned work finishing normally.
        #expect(finished.withLock { $0 })
    }

    @Test("withTimeout returns a value that arrives before the deadline")
    func withTimeoutPassesThroughFastSuccess() async throws {
        let value = try await withTimeout(.seconds(5)) { "done" }
        #expect(value == "done")
    }

    @Test("withTimeout rethrows the operation's own error rather than a timeout")
    func withTimeoutRethrowsOperationError() async {
        struct Boom: Error, Equatable {}
        do {
            _ = try await withTimeout(.seconds(5)) { () async throws -> String in
                throw Boom()
            }
            Issue.record("expected the operation's error to propagate")
        } catch is Boom {
            // Correct: a thrown operation must not be reported as a timeout.
        } catch {
            Issue.record("expected Boom, got \(error)")
        }
    }

    @Test("withTimeout resumes exactly once when completion and deadline race")
    func withTimeoutResumesOnceUnderRace() async {
        // Repeat with the operation finishing right around the deadline. A
        // double-resume trips the checked continuation and crashes the process,
        // so surviving the loop is the assertion.
        for _ in 0..<40 {
            let value = try? await withTimeout(.milliseconds(5)) {
                try? await Task.sleep(for: .milliseconds(5))
                return 1
            }
            #expect(value == nil || value == 1)
        }
    }

    // MARK: drainRewriteTasks

    /// Rewriter whose call parks forever — a wedged on-device FM request.
    /// It ignores cancellation, exactly like `LanguageModelSession.respond`.
    private struct WedgedRewriter: TranscriptRewriter {
        let gate: ManualGate
        let entered: ManualGate

        func rewrite(_ text: String) async -> String {
            entered.open()
            await gate.wait()
            return text
        }
    }

    @Test("The rewrite drain returns at its deadline when a rewrite never does")
    func drainIsBoundedByItsDeadline() async {
        let gate = ManualGate()
        let entered = ManualGate()
        // Independent of every assertion below: a regression fails the test
        // rather than wedging the suite.
        defer { gate.open() }

        let service = TranscriptionService()
        await service.primeRewriteDrainForTesting(
            rewriter: WedgedRewriter(gate: gate, entered: entered)
        )
        await service.spawnRewriteForTesting(text: "a wedged utterance", timestamp: 0)

        // Confirm the rewrite genuinely reached the wedged rewriter. Without
        // this, a green result would prove nothing about the drain.
        await entered.wait()
        #expect(await service.activeRewriteTaskCountForTesting == 1)

        let start = ContinuousClock.now
        await service.drainRewriteTasksForTesting()
        let elapsed = start.duration(to: .now)

        // The drain's own bound is 5s. Before the fix this never returned at
        // all: the timeout branch is what resumes the continuation the other
        // task-group child was parked on, so the group could not unwind.
        #expect(elapsed < .seconds(10), "drain took \(elapsed) with a wedged rewrite")
        // The timeout path must also clear the bookkeeping it abandoned.
        #expect(await service.activeRewriteTaskCountForTesting == 0)
    }

    @Test("A rewrite that finishes normally drains without waiting out the deadline")
    func drainReturnsEarlyOnNaturalCompletion() async {
        let service = TranscriptionService()
        await service.primeRewriteDrainForTesting(rewriter: HeuristicRewriter())
        await service.spawnRewriteForTesting(text: "a normal utterance", timestamp: 0)

        let start = ContinuousClock.now
        await service.drainRewriteTasksForTesting()
        let elapsed = start.duration(to: .now)

        // Must not sit out the 5s drain timeout when nothing is wedged.
        #expect(elapsed < .seconds(2), "natural drain took \(elapsed)")
        #expect(await service.activeRewriteTaskCountForTesting == 0)
    }

    @Test("A drain with nothing in flight returns immediately")
    func drainWithNoWorkIsImmediate() async {
        let service = TranscriptionService()
        await service.primeRewriteDrainForTesting(rewriter: HeuristicRewriter())

        let start = ContinuousClock.now
        await service.drainRewriteTasksForTesting()
        #expect(start.duration(to: .now) < .seconds(1))
    }
}
