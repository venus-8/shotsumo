import ServiceManagement
import XCTest

@testable import ShotSumo

/// The one piece of `LaunchAtLogin` this suite can exercise without touching the machine's real
/// login items: the pure `SMAppService.Status` -> `LaunchAtLogin.State` mapping.
///
/// **Never calls `LaunchAtLogin.setEnabled(_:)`, `LaunchAtLogin.current`, or anything else that
/// reaches the real `SMAppService.mainApp`.** This suite runs on the owner's own dev machine, and
/// mutating the real login item registration as a side effect of `make test` would be exactly the
/// kind of silent, surprising behavior issue #347 exists to avoid in the shipped app itself.
final class LaunchAtLoginTests: XCTestCase {
    func testEnabledStatusMapsToEnabled() {
        XCTAssertEqual(LaunchAtLogin.state(for: .enabled), .enabled)
    }

    func testNotRegisteredStatusMapsToDisabled() {
        // The default a fresh install starts in — issue #347 requires opt-in, off until the user
        // flips the switch themselves.
        XCTAssertEqual(LaunchAtLogin.state(for: .notRegistered), .disabled)
    }

    func testRequiresApprovalStatusMapsToRequiresApproval() {
        XCTAssertEqual(LaunchAtLogin.state(for: .requiresApproval), .requiresApproval)
    }

    func testNotFoundStatusMapsToDisabled() {
        // First-run / never-registered main apps often report `.notFound` until `register()` runs
        // (issue #369) — same toggleable "off" state as `.notRegistered`.
        XCTAssertEqual(LaunchAtLogin.state(for: .notFound), .disabled)
    }

    /// `SMAppService.Status` is not documented as a frozen enum, so a future SDK can add a case
    /// this build has never heard of. `rawValue: 99` can never match a real, known case, standing
    /// in for exactly that: whatever case it is, it must fail safe as `.unavailable` rather than
    /// trap or, worse, silently read as `.enabled`.
    func testUnknownFutureStatusFailsSafeToUnavailable() {
        guard let unknownStatus = SMAppService.Status(rawValue: 99) else {
            XCTFail("SMAppService.Status(rawValue: 99) should still construct — it's a plain Int enum")
            return
        }
        XCTAssertEqual(LaunchAtLogin.state(for: unknownStatus), .unavailable)
    }
}
