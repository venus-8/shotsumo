import os
import XCTest

@testable import ShotSumo

/// A suspension nothing but this test can end: it ignores cancellation entirely, which is exactly
/// how ScreenCaptureKit's completion-handler bridges behave when the window server has wedged.
/// `Task.sleep` is not a substitute — it *is* cancellable, so an implementation that merely
/// cancelled the losing task would still look fast against it while hanging in production.
///
/// The one-shot handling mirrors `OneShotSignal` in `ScreenCapture.swift`, for the same reason:
/// `resume()` can arrive before `wait()` has suspended, and a `CheckedContinuation` resumed twice
/// is a crash. The test resumes it once its assertions are done, so no task is left hanging in the
/// test process.
private final class ManualSuspension: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Void, Never>?
        var resumed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadyResumed: Bool = state.withLock { state in
                if state.resumed { return true }
                state.continuation = continuation
                return false
            }
            if alreadyResumed { continuation.resume() }
        }
    }

    func resume() {
        let waiting: CheckedContinuation<Void, Never>? = state.withLock { state in
            guard !state.resumed else { return nil }
            state.resumed = true
            defer { state.continuation = nil }
            return state.continuation
        }
        waiting?.resume()
    }
}

private struct SampleError: Error, Equatable {}

/// `ScreenCapture.withDeadline(_:_:)` — the bound issue #245 put under every ScreenCaptureKit
/// await, so a wedged window server costs one screenshot instead of every capture for the rest of
/// the session (`AppController.isCapturing` stays set for as long as the pipeline is awaiting).
///
/// The helper itself is what is tested here, never a real SCK call: those need the Screen Recording
/// grant, they cannot be made to hang on demand, and the whole point of the deadline is what happens
/// when the system does not answer. Four properties matter and all four are cheap to assert — the
/// value comes back, the caller is released on time, the operation's own error survives, and a
/// genuinely stuck operation does not hold the caller.
final class DeadlineTests: XCTestCase {
    func testAnOperationThatFinishesInTimeReturnsItsValue() async throws {
        let value = try await ScreenCapture.withDeadline(.seconds(10)) { 42 }
        XCTAssertEqual(value, 42)
    }

    func testAnOperationThatOutlivesItsDeadlineThrowsTimeoutError() async {
        do {
            _ = try await ScreenCapture.withDeadline(.milliseconds(20)) {
                try await Task.sleep(for: .seconds(60))
                return 42
            }
            XCTFail("an operation that outlives its deadline must not return a value")
        } catch is ScreenCapture.TimeoutError {
            // Expected.
        } catch {
            XCTFail("expected a TimeoutError, got \(error)")
        }
    }

    /// A failure of the operation is the operation's failure, not a timeout: the capture paths
    /// distinguish the two in the log (`result=timeout` versus the SCK error text), so the helper
    /// must not flatten them.
    func testTheOperationsOwnErrorIsPropagatedUnchanged() async {
        do {
            _ = try await ScreenCapture.withDeadline(.seconds(10)) { () async throws -> Int in
                throw SampleError()
            }
            XCTFail("an operation that throws must not return a value")
        } catch is SampleError {
            // Expected.
        } catch {
            XCTFail("expected the operation's own error, got \(error)")
        }
    }

    /// The property the whole helper exists for: an operation that will never come back and cannot
    /// be cancelled must not hold the caller past the deadline. This is what a `withThrowingTaskGroup`
    /// implementation could not give — a group waits for its children before it returns.
    func testAStuckUncancellableOperationDoesNotHoldTheCaller() async {
        let stuck = ManualSuspension()
        let start = DispatchTime.now()

        do {
            _ = try await ScreenCapture.withDeadline(.milliseconds(50)) { () async throws -> Int in
                await stuck.wait()
                return 42
            }
            XCTFail("a stuck operation must not return a value")
        } catch is ScreenCapture.TimeoutError {
            // Expected.
        } catch {
            XCTFail("expected a TimeoutError, got \(error)")
        }

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        // Generous against a loaded CI machine while still failing outright if the caller was made
        // to wait for the operation itself, which never finishes on its own.
        XCTAssertLessThan(elapsedMs, 2_000, "the deadline released the caller after \(elapsedMs) ms")

        // Let the abandoned task finish so nothing is left suspended for the rest of the suite.
        stuck.resume()
    }
}
