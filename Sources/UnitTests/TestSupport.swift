import AppKit
import ImageIO
import XCTest

/// Shared helpers for the in-process unit suite (`ShotSumoUnitTests`, issue #157).
///
/// The defining property of this suite is that it runs **inside the app**. The target is hosted by
/// ShotSumo.app (`TEST_HOST` in `project.yml`), so the test bundle is loaded into a real, signed,
/// sandboxed ShotSumo process and calls the production types directly — no second process, no
/// system automation grant, no synthesized clicks, and none of the two-containers path juggling
/// the XCUITest suite has to do (see `Resources/ShotSumoUITests.entitlements`).
///
/// The flip side, and the reason most of this file exists: the tests share the app's real global
/// state. `UserDefaults.standard` is the preference domain a person using ShotSumo on this machine
/// owns, and `NSPasteboard.general` is their actual clipboard. Anything a test writes there has to
/// be captured first and put back afterwards.

// MARK: - Preference isolation

/// Captures and restores the `UserDefaults.standard` keys a test writes.
///
/// `SettingsStore` is hard-wired to `UserDefaults.standard` by design (it is app preferences, not
/// injectable configuration), and in a hosted unit test that is the app's own preference plist —
/// so a test that flipped `closeEditorAfterCopy` and walked away would leave a real setting
/// changed. That is the same class of bug already fixed once on this branch, back when the
/// XCUITest save-folder hook still went through `SettingsStore.outputFolder`'s persisting setter
/// (issue #120).
///
/// Restore writes the captured object back, or **removes** the key when it was absent. "Absent" is
/// a distinct, meaningful state here: every close/reveal/spotlight-outline toggle reads a missing
/// key as ON (see `SettingsStore`), so writing `false` over a key that was never set would quietly
/// change behaviour instead of restoring it.
///
/// Call `restore()` from `tearDown`, not from a test-local `defer`: XCTest runs teardown on every
/// exit path a test can take, including an assertion failure that aborts the method.
struct DefaultsSnapshot {
    /// Key → its value before this test touched it. A `nil` value means the key was absent.
    private var saved: [String: Any?] = [:]

    /// Records `key`'s current value, once. A repeat call keeps the first capture, so the value
    /// restored is always the one from before the test started rather than an intermediate one.
    mutating func capture(_ key: String) {
        guard !saved.keys.contains(key) else { return }
        saved[key] = UserDefaults.standard.object(forKey: key)
    }

    /// Captures then writes — the only way a test should touch a preference key.
    mutating func set(_ key: String, _ value: Any) {
        capture(key)
        UserDefaults.standard.set(value, forKey: key)
    }

    /// Captures then removes, so a test can exercise the "key has never been set" default path.
    mutating func remove(_ key: String) {
        capture(key)
        UserDefaults.standard.removeObject(forKey: key)
    }

    func restore() {
        for (key, value) in saved {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }
}

// MARK: - Pasteboard isolation

/// Snapshot of the real clipboard, taken before a test runs a copy and written back afterwards.
///
/// `Exporter.copyToPasteboard` targets `NSPasteboard.general` — the general pasteboard *is* the
/// feature, so there is nothing to inject. Same discipline as `DefaultsSnapshot`: capture in
/// `setUp`, restore from `tearDown`.
///
/// An empty snapshot means the clipboard was already empty, and restore is then skipped rather
/// than forcing a clear — leaving the pasteboard as-is is closer to "untouched" than emptying it.
struct PasteboardSnapshot {
    private var items: [[NSPasteboard.PasteboardType: Data]] = []

    mutating func capture() {
        items = NSPasteboard.general.pasteboardItems?.map { item in
            var typed: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    typed[type] = data
                }
            }
            return typed
        } ?? []
    }

    func restore() {
        guard !items.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(items.map { typed -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in typed {
                item.setData(data, forType: type)
            }
            return item
        })
    }
}

// MARK: - Fixtures

/// Solid-fill `CGImage` standing in for a capture.
///
/// Built with `CGContext` rather than an `NSBitmapImageRep` round-trip because a `CGImage` is what
/// every type under test actually consumes (`CanvasView.init`, `EditorWindowController.init`,
/// `flatten(base:annotations:)`), so there is no PNG to decode in the middle.
///
/// Deliberately small: these fixtures become real editor windows, and a window the size of a 5K
/// capture would be both slow to composite and rude to put on screen during a routine `make test`.
func makeFixtureImage(width: Int, height: Int) throws -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw TestFixtureError.contextAllocationFailed
    }
    ctx.setFillColor(CGColor(red: 0.0, green: 0.6, blue: 0.65, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = ctx.makeImage() else {
        throw TestFixtureError.imageRenderFailed
    }
    return image
}

enum TestFixtureError: Error {
    case contextAllocationFailed
    case imageRenderFailed
}

/// Pixel dimensions of encoded image bytes — the assertion that an export kept the capture's
/// native resolution rather than a point-sized or resampled version of it.
///
/// Format-agnostic on purpose (issue #176): ImageIO decodes PNG, AVIF and HEIC through the same
/// `CGImageSource`, so the same check covers every format `SettingsStore.ImageFormat` offers.
func pixelSize(ofEncodedImage data: Data) -> (width: Int, height: Int)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return nil }
    return (image.width, image.height)
}

/// The DPI an export stamped into its metadata — 72 × the capture's backing scale factor. Read back
/// from the encoded bytes, since that is the only place the value actually lives.
func dpi(ofEncodedImage data: Data) -> (width: Double, height: Double)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyDPIWidth] as? Double,
          let height = properties[kCGImagePropertyDPIHeight] as? Double
    else { return nil }
    return (width, height)
}

// MARK: - Waiting

/// Polls `condition` until it holds or `timeout` elapses.
///
/// `await Task.sleep` rather than `RunLoop.run(until:)`: the export path hands its expensive half
/// to a background task and resumes on the main actor (`EditorWindowController.export`), and
/// suspending an async `@MainActor` test is what lets that continuation actually run. A busy loop
/// or a synchronous sleep would hold the main actor and deadlock against the thing being waited
/// for.
@MainActor
func waitUntil(
    timeout: TimeInterval = 10,
    poll: Duration = .milliseconds(20),
    _ condition: () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: poll)
    }
    return condition()
}
