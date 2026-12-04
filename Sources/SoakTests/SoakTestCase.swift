import Foundation
import OSLog
import XCTest

/// The scenarios this suite actually loops, and the divisor the time budget is split by.
///
/// One case per looping scenario, and the runner takes a case rather than a string, so adding a
/// scenario without adding it here is a compile error at the call site instead of a budget that
/// silently over-runs. Scenarios that only ever `XCTSkip` (the overlay, the paywall — see
/// `MemorySoakTests`) are deliberately **absent**: they consume no time, so counting them would
/// hand a third of the run to nothing.
enum SoakScenario: String, CaseIterable {
    case editorChurn
    case undoAndMosaicChurn
    case exportChurn
    case textSessionChurn
}

/// How long to run and how much growth to tolerate, read from the environment.
///
/// Both values arrive as environment variables rather than as build settings because they change
/// per run, not per checkout: a smoke run is `SOAK_MINUTES=1`, a real one is 30 or 60. See
/// `Makefile`'s `soak` target for how `xcodebuild` is made to forward them into the test host
/// (`TEST_RUNNER_` prefixed settings).
struct SoakConfiguration {
    static let minutesVariable = "SOAK_MINUTES"
    static let growthLimitVariable = "SOAK_GROWTH_LIMIT_MB"

    /// A smoke-run default, not a real soak: one minute split four ways is a few seconds per
    /// scenario, which proves the harness runs and prints numbers but proves nothing about a leak.
    static let defaultMinutes: Double = 1
    /// Deliberately generous. A hosted test process shares its footprint with the whole app —
    /// AppKit's own caches, Core Image's GPU-backed intermediates, the font cache — and those grow
    /// on first use of anything and then plateau. A tighter limit would fail on the plateau rather
    /// than on a leak; a real leak in any of these scenarios runs away far past 64 MB.
    static let defaultGrowthLimitMB: Double = 64

    let minutes: Double
    let minutesFromEnvironment: Bool
    let growthLimitMB: Double
    let growthLimitFromEnvironment: Bool

    var totalSeconds: TimeInterval { minutes * 60 }
    var secondsPerScenario: TimeInterval { totalSeconds / Double(SoakScenario.allCases.count) }
    var growthLimitBytes: Double { growthLimitMB * 1024 * 1024 }

    static func current(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> SoakConfiguration {
        // A value that is present but unreadable (a typo, an empty string) falls back to the
        // default rather than to zero: a soak that silently ran for no time at all and passed is
        // the worst possible failure mode for this suite, since it looks exactly like a clean run.
        let minutes = environment[minutesVariable].flatMap(Double.init).filter { $0 > 0 }
        let limit = environment[growthLimitVariable].flatMap(Double.init).filter { $0 > 0 }
        return SoakConfiguration(
            minutes: minutes ?? defaultMinutes,
            minutesFromEnvironment: minutes != nil,
            growthLimitMB: limit ?? defaultGrowthLimitMB,
            growthLimitFromEnvironment: limit != nil
        )
    }
}

private extension Optional where Wrapped == Double {
    func filter(_ isIncluded: (Double) -> Bool) -> Double? {
        guard let self, isIncluded(self) else { return nil }
        return self
    }
}

/// A weak reference a scenario can hand from inside one closure to another.
///
/// `weak var` declared inside a closure body cannot be shared with the `afterIteration` hook that
/// has to read it (see `SoakTestCase.soak`), and a strong box would defeat the entire point.
final class WeakRef<Object: AnyObject> {
    weak var value: Object?
    init() {}
}

/// What one scenario measured. Printed whether or not the assertion passes — a passing soak whose
/// numbers nobody can read is not evidence of anything.
struct SoakResult {
    let scenario: SoakScenario
    let warmUpIterations: Int
    let measuredIterations: Int
    let warmUpSeconds: TimeInterval
    let measuredSeconds: TimeInterval
    let afterWarmUpBytes: UInt64
    let peakBytes: UInt64
    let finalBytes: UInt64
    let limitBytes: Double
    /// Scenario-specific counters (objects still alive, files left behind …), printed as-is.
    let notes: [String: String]

    /// Signed, because a scenario that ends *below* its post-warm-up baseline is a real and
    /// informative outcome (a cache that was reclaimed), not a number to clamp to zero.
    var deltaBytes: Double { Double(finalBytes) - Double(afterWarmUpBytes) }
    var megabytesPerThousandIterations: Double {
        guard measuredIterations > 0 else { return 0 }
        return (deltaBytes / (1024 * 1024)) / Double(measuredIterations) * 1000
    }
    var withinLimit: Bool { deltaBytes <= limitBytes }

    /// Two aligned lines per scenario. Fixed field order so a run can be diffed against an earlier
    /// one with `grep '\[soak\]'` and nothing more clever than that.
    func table() -> String {
        func mb(_ bytes: UInt64) -> String { String(format: "%.1f", Footprint.megabytes(bytes)) }
        func mbd(_ bytes: Double) -> String { String(format: "%+.1f", bytes / (1024 * 1024)) }
        var lines = [
            "[soak] scenario=\(scenario.rawValue) warmUpIterations=\(warmUpIterations) "
                + "measuredIterations=\(measuredIterations) "
                + String(format: "warmUpS=%.1f measuredS=%.1f", warmUpSeconds, measuredSeconds),
            "[soak]   afterWarmUpMB=\(mb(afterWarmUpBytes)) peakMB=\(mb(peakBytes)) "
                + "finalMB=\(mb(finalBytes)) deltaMB=\(mbd(deltaBytes)) "
                + String(format: "mbPer1000Iterations=%+.2f", megabytesPerThousandIterations)
                + String(format: " limitMB=%.0f", limitBytes / (1024 * 1024))
                + " verdict=\(withinLimit ? "within" : "OVER")"
        ]
        if !notes.isEmpty {
            let rendered = notes.keys.sorted().map { "\($0)=\(notes[$0] ?? "")" }.joined(separator: " ")
            lines.append("[soak]   \(rendered)")
        }
        return lines.joined(separator: "\n")
    }
}

/// Base class for the long-running memory soak suite (`ShotSumoSoakTests`, issue #241).
///
/// **This target is never run by `make test` and never by CI.** It lives in a scheme of its own
/// (`ShotSumoSoak`) precisely so that a bare `xcodebuild test` on the `ShotSumo` scheme cannot drag
/// it in the way it drags in the XCUITest suite — see `project.yml`. `make soak` is the only entry
/// point, and it is an on-demand check, run before a release or after touching an editor / capture
/// / export lifetime.
///
/// It is hosted by the app for exactly the reasons `ShotSumoUnitTests` is (see
/// `Sources/UnitTests/TestSupport.swift`): the bundle is loaded into a real, signed, sandboxed
/// ShotSumo process, so the types under test allocate in the same address space this class
/// measures. A second-process design could not measure anything at all.
///
/// **The shape every scenario follows**, and why:
///
///   1. **Warm up.** First use of anything in AppKit, Core Image, Core Text or ImageIO allocates
///      caches that are never freed and never grow again. Sampling before those exist measures
///      one-time cost as if it were a leak. The warm-up is run in full even when it overruns the
///      time budget — a truncated warm-up makes the baseline meaningless, and `warmUpS` in the
///      report is there so an overrun is visible rather than silent.
///   2. **Sample the baseline** once the warm-up is done. Everything asserted on is measured
///      against this, never against the footprint at process start.
///   3. **Loop until the budget is spent**, sampling every `sampleEvery` iterations to track the
///      peak. At least one measured iteration always runs, however small the budget.
///   4. **Assert `final - baseline <= limit`**, and print the table either way.
///
/// Two mechanical details are load-bearing rather than stylistic. Each iteration runs inside its
/// own `autoreleasepool`, because a test method is one long autorelease scope and every
/// autoreleased AppKit object would otherwise be held to the end of the scenario and read as
/// unbounded growth. And any scenario that puts an `NSWindow` on screen pumps the main run loop
/// between iterations (`pumpRunLoopSeconds`), because AppKit defers real window teardown to a
/// later turn of the run loop — without the pump, correct code looks like it leaks a window per
/// iteration.
@MainActor
class SoakTestCase: XCTestCase {

    let configuration = SoakConfiguration.current()

    private static let log = Logger(subsystem: "app.shotsumo", category: "soak")
    /// The run header is a property of the process, not of a scenario — printed once, ahead of the
    /// first table, so a captured log says what the numbers below it were produced under.
    private static var didPrintHeader = false

    // MARK: - Running a scenario

    /// Runs one scenario's loop and asserts its growth. Returns the result it printed.
    ///
    /// - Parameters:
    ///   - scenario: which slice of the time budget this takes.
    ///   - warmUpIterations: iterations run before the baseline is sampled. Size it so every cache
    ///     the scenario touches — including a bounded history that has to reach its plateau — is
    ///     already full.
    ///   - sampleEvery: how often the peak is re-read. Reading the footprint is a `task_info` call,
    ///     cheap but not free, and reading it every iteration would show up in a scenario whose
    ///     iterations are themselves cheap.
    ///   - pumpRunLoopSeconds: how long to turn the main run loop between iterations. **Never
    ///     zero.** This app's cleanup is run-loop driven — AppKit's own autorelease pool, delayed
    ///     performs, `DispatchQueue.main.async` continuations, window teardown — so a loop that
    ///     drives the types under test as fast as a `while` will go, and never lets the run loop
    ///     turn, measures a process that has been forbidden to tidy up. Measured on the mosaic
    ///     scenario at `SOAK_MINUTES=1`: with no turn, +520 MB over 28 000 iterations; with a
    ///     one-millisecond turn, **−2.0 MB** over 3 566. The default below is that one millisecond;
    ///     scenarios that put a window on screen ask for more.
    ///   - notes: scenario-specific counters to print, evaluated after the loop.
    ///   - afterIteration: runs once per iteration **outside** that iteration's autorelease pool.
    ///     This is where a "did it deallocate?" check has to live, and putting it anywhere else is
    ///     the subtlest mistake this harness can make: an object handed to `autorelease` is held by
    ///     the innermost pool, so a check made from inside `iteration` is asking whether an object
    ///     has been released by a pool that cannot possibly have drained yet. It always answers no
    ///     — a whole run of correct code reported as a leak per iteration.
    ///   - iteration: one iteration, given its index. Kept synchronous on purpose — `autoreleasepool`
    ///     cannot wrap an `await`, and every scenario here has a synchronous seam available.
    @discardableResult
    func soak(
        _ scenario: SoakScenario,
        warmUpIterations: Int,
        sampleEvery: Int = 25,
        pumpRunLoopSeconds: TimeInterval = 0.001,
        notes: () -> [String: String] = { [:] },
        afterIteration: (Int) throws -> Void = { _ in },
        iteration: (Int) throws -> Void
    ) throws -> SoakResult {
        Self.printHeaderIfNeeded(configuration)

        let deadline = Date().addingTimeInterval(configuration.secondsPerScenario)
        var index = 0

        let warmUpStarted = Date()
        while index < warmUpIterations {
            try autoreleasepool { try iteration(index) }
            try afterIteration(index)
            pump(pumpRunLoopSeconds)
            index += 1
        }
        let warmUpSeconds = Date().timeIntervalSince(warmUpStarted)

        let baseline = try footprint()
        var peak = baseline
        var measured = 0
        let measuredStarted = Date()
        repeat {
            try autoreleasepool { try iteration(index) }
            try afterIteration(index)
            pump(pumpRunLoopSeconds)
            index += 1
            measured += 1
            if measured % sampleEvery == 0 { peak = max(peak, try footprint()) }
        } while Date() < deadline
        let measuredSeconds = Date().timeIntervalSince(measuredStarted)

        // One last settle before the final reading. The loop stops the instant the budget runs out,
        // which is mid-flight by construction: the last iterations' deferred AppKit teardown is
        // still outstanding, and reading the footprint there charges this scenario for work that is
        // already scheduled to undo itself. Half a second is far longer than a drain takes and far
        // shorter than a leak takes to disappear, which is the only property required of it.
        pump(max(pumpRunLoopSeconds, 0.5))
        let final = try footprint()
        peak = max(peak, final)

        let result = SoakResult(
            scenario: scenario,
            warmUpIterations: warmUpIterations,
            measuredIterations: measured,
            warmUpSeconds: warmUpSeconds,
            measuredSeconds: measuredSeconds,
            afterWarmUpBytes: baseline,
            peakBytes: peak,
            finalBytes: final,
            limitBytes: configuration.growthLimitBytes,
            notes: notes()
        )
        report(result)

        XCTAssertTrue(
            result.withinLimit,
            """
            \(scenario.rawValue) grew by \
            \(String(format: "%.1f", result.deltaBytes / (1024 * 1024))) MB over \
            \(measured) measured iterations, past the \
            \(String(format: "%.0f", configuration.growthLimitMB)) MB limit. \
            Read the [soak] table above before touching \(SoakConfiguration.growthLimitVariable) — \
            the limit is the question, not the answer.
            """
        )
        return result
    }

    // MARK: - Primitives scenarios use

    /// Turns the main run loop for `seconds`, so AppKit can finish work it deferred.
    ///
    /// A nested `RunLoop.run(until:)` rather than an `await Task.sleep`: this class's scenarios are
    /// synchronous, and the thing being waited for is the main run loop's own deferred work
    /// (window teardown, `performSelector:afterDelay:`, the autorelease pool the run loop owns) —
    /// which only a turn of that run loop performs.
    func pump(_ seconds: TimeInterval) {
        guard seconds > 0 else { return }
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// Pumps the run loop in short steps until `isSettled()` holds, or `timeout` elapses. Returns
    /// whether it settled.
    ///
    /// The distinction this exists to draw is the one that decides whether a soak result means
    /// anything: **deferred is not leaked**. AppKit tears a window down, drops a first responder and
    /// drains its own autorelease pool on later turns of the run loop, so an object that is still
    /// alive the instant after `close()` is behaving correctly. A fixed-length pump conflates the
    /// two — a loop faster than AppKit's drain reports every single iteration as a leak, which is
    /// exactly what a first version of this suite did. Waiting on the condition instead means a
    /// reported survivor is one that outlived a whole second of run loop, which no correct teardown
    /// does.
    @discardableResult
    func drain(
        timeout: TimeInterval = 1.0,
        step: TimeInterval = 0.002,
        until isSettled: () -> Bool
    ) -> Bool {
        if isSettled() { return true }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            pump(step)
            if isSettled() { return true }
        }
        return isSettled()
    }

    /// The current footprint, or a test failure. Never a guessed number.
    func footprint() throws -> UInt64 {
        try XCTUnwrap(Footprint.bytes(), "task_info(TASK_VM_INFO) refused to report a footprint")
    }

    // MARK: - Reporting

    private func report(_ result: SoakResult) {
        let table = result.table()
        // Both, deliberately: `print` is what lands in a captured `xcodebuild` log, and the
        // `Logger` line is what a `log stream --predicate 'subsystem == "app.shotsumo"'` on
        // another machine can pick up without the build log at all.
        print(table)
        Self.log.info("\(table, privacy: .public)")
    }

    private static func printHeaderIfNeeded(_ configuration: SoakConfiguration) {
        guard !didPrintHeader else { return }
        didPrintHeader = true
        let header = """
            [soak] run \(SoakConfiguration.minutesVariable)=\(configuration.minutes) \
            (\(configuration.minutesFromEnvironment ? "env" : "default")) \
            \(SoakConfiguration.growthLimitVariable)=\(configuration.growthLimitMB) \
            (\(configuration.growthLimitFromEnvironment ? "env" : "default")) \
            loopingScenarios=\(SoakScenario.allCases.count) \
            secondsPerScenario=\(String(format: "%.1f", configuration.secondsPerScenario))
            """
        print(header)
        log.info("\(header, privacy: .public)")
    }
}
