import AppKit
import ImageIO
import XCTest

@testable import ShotSumo

/// The encode-and-write half of an export, once per format (issue #176).
///
/// `EditorExportTests` covers the editor driving an export end to end and pins the format to PNG to
/// do it; this suite is the matrix that pins nothing and walks
/// `SettingsStore.ImageFormat.allCases`, so adding a fourth format makes these tests cover it
/// automatically. It calls `Exporter` directly rather than through an editor window: nothing here
/// needs a window on screen, and the assertions are about bytes on disk.
///
/// One piece of the app's real global state is borrowed and put back — the save-format preference,
/// which lives in `UserDefaults.standard` like every other one (see `TestSupport.swift`). The copy
/// test borrows the clipboard as well.
final class ExporterFormatTests: XCTestCase {
    /// Fixture pixel size. Nothing here composites a window, so this only has to be big enough that
    /// a lossy encoder produces a real file.
    private static let fixtureWidth = 320
    private static let fixtureHeight = 200
    /// A 2× capture, so the DPI assertion below has something to distinguish from plain 72.
    private static let fixtureScale: CGFloat = 2.0

    private static let saveFormatKey = "saveFormat"

    private var defaults = DefaultsSnapshot()
    private var pasteboard = PasteboardSnapshot()
    /// Save target for the run, inside the app's own sandbox container — the narrowest writable
    /// location that needs no entitlement at all. Same choice, for the same reason, as
    /// `EditorExportTests`.
    private var saveFolder: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        saveFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("shotsumo-format-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        pasteboard.capture()
    }

    override func tearDownWithError() throws {
        defaults.restore()
        pasteboard.restore()
        try? FileManager.default.removeItem(at: saveFolder)
    }

    // MARK: - Encode

    /// The one thing every format has to do: produce bytes ImageIO can read back as the same picture
    /// at the capture's native pixel size. A lossy codec changes pixel *values* — that is the deal —
    /// but resolution and the DPI stamp are not negotiable, and the DPI is the piece most at risk
    /// here: it used to be implied by `NSBitmapImageRep.size` and is now explicit metadata.
    func testEveryFormatEncodesDecodableDataAtTheCapturesNativePixelSize() throws {
        let image = try makeFixtureImage(width: Self.fixtureWidth, height: Self.fixtureHeight)

        for format in SettingsStore.ImageFormat.allCases {
            let data = try XCTUnwrap(
                Exporter.encodedData(from: image, format: format, scale: Self.fixtureScale),
                "\(format) produced no data at all"
            )
            XCTAssertFalse(data.isEmpty, "\(format) produced empty data")

            let size = try XCTUnwrap(
                pixelSize(ofEncodedImage: data),
                "\(format) bytes did not decode back to an image"
            )
            XCTAssertEqual(size.width, Self.fixtureWidth, "\(format) must keep the native pixel width")
            XCTAssertEqual(size.height, Self.fixtureHeight, "\(format) must keep the native pixel height")

            let stamped = try XCTUnwrap(dpi(ofEncodedImage: data), "\(format) carried no DPI metadata")
            XCTAssertEqual(stamped.width, 144, "\(format) must stamp 72 dpi × the 2× capture scale")
            XCTAssertEqual(stamped.height, 144, "\(format) must stamp 72 dpi × the 2× capture scale")
        }
    }

    /// PNG is the only lossless case, so it is worth asserting outright rather than inferring from
    /// `isLossless`: the bytes decode to the exact capture, pixel for pixel. If this ever fails, the
    /// encode path has started resampling or re-encoding something.
    func testPNGReproducesTheCaptureExactly() throws {
        let image = try makeFixtureImage(width: Self.fixtureWidth, height: Self.fixtureHeight)
        let data = try XCTUnwrap(Exporter.encodedData(from: image, format: .png, scale: Self.fixtureScale))
        let decoded = try XCTUnwrap(decodeImage(data), "PNG bytes did not decode")

        XCTAssertEqual(rgbaBytes(of: decoded), rgbaBytes(of: image), "PNG must be pixel-exact")
    }

    // MARK: - Save

    /// The file the user ends up with: named for the chosen format, and readable.
    ///
    /// The preference is written through `DefaultsSnapshot` rather than passed to
    /// `Exporter.save(_:to:scale:format:)` as an argument on purpose — `format` defaults to
    /// `SettingsStore.saveFormat`, and it is that default that the editor's save path actually
    /// relies on (it never passes a format). Overriding it here would test the parameter and skip
    /// the wiring.
    func testSaveWritesTheChosenFormatWithItsOwnExtension() throws {
        let image = try makeFixtureImage(width: Self.fixtureWidth, height: Self.fixtureHeight)

        for format in SettingsStore.ImageFormat.allCases {
            defaults.set(Self.saveFormatKey, format.rawValue)

            let url = try XCTUnwrap(
                Exporter.save(image, to: saveFolder, scale: Self.fixtureScale),
                "\(format) save returned no URL"
            )
            XCTAssertEqual(
                url.pathExtension, format.fileExtension,
                "A \(format) save must land as .\(format.fileExtension), not \(url.lastPathComponent)"
            )
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: url.path),
                "\(format) save reported \(url.path) but wrote nothing there"
            )

            let size = try XCTUnwrap(
                pixelSize(ofEncodedImage: try Data(contentsOf: url)),
                "The saved \(format) file did not decode"
            )
            XCTAssertEqual(size.width, Self.fixtureWidth, "\(format) must keep the native pixel width")
            XCTAssertEqual(size.height, Self.fixtureHeight, "\(format) must keep the native pixel height")
        }
    }

    /// Two saves in a row must leave two files whatever the format is. The uniquifier appends
    /// `_2` before the extension, and it reads that extension off the name it was handed rather
    /// than assuming `.png` — this is the assertion that keeps it that way.
    func testCollidingSavesKeepTheChosenExtension() throws {
        let image = try makeFixtureImage(width: Self.fixtureWidth, height: Self.fixtureHeight)
        defaults.set(Self.saveFormatKey, SettingsStore.ImageFormat.avif.rawValue)

        let first = try XCTUnwrap(Exporter.save(image, to: saveFolder, scale: Self.fixtureScale))
        let second = try XCTUnwrap(Exporter.save(image, to: saveFolder, scale: Self.fixtureScale))

        XCTAssertNotEqual(first, second, "The second save must not overwrite the first")
        for url in [first, second] {
            XCTAssertEqual(url.pathExtension, "avif", "Uniquified names keep the format's extension: \(url.lastPathComponent)")
        }
        let written = (try FileManager.default.contentsOfDirectory(at: saveFolder, includingPropertiesForKeys: nil))
            .filter { $0.pathExtension == "avif" }
        XCTAssertEqual(written.count, 2, "Two saves, two files")
    }

    // MARK: - Flatten

    /// A wide-gamut capture must come out of the flatten still wide-gamut.
    ///
    /// The capture path asks ScreenCaptureKit for the display's own colour space on purpose, so a
    /// screenshot of a Display P3 screen arrives with P3 primaries; the flatten used to composite it
    /// into a hard-coded sRGB context, which converts on the way in and clips every colour outside
    /// the smaller gamut. Nothing downstream could undo that — the flatten is where the exported
    /// pixels are decided — and the only symptom was that saturated regions of a screenshot looked
    /// duller than the screen they were taken from.
    func testFlattenKeepsAWideGamutCapturesColourSpace() throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let base = try makeFixture(width: 64, height: 48, in: p3, alpha: .premultipliedLast)
        XCTAssertEqual(base.colorSpace?.name, CGColorSpace.displayP3, "The fixture itself must be P3")

        let flat = try XCTUnwrap(flatten(base: base, annotations: []), "The flatten produced no image")
        XCTAssertEqual(flat.colorSpace?.name, base.colorSpace?.name,
                       "A P3 capture must not be flattened through an sRGB context")
    }

    /// An sRGB capture — every capture on a non-wide-gamut display, and every fixture in this suite
    /// — is unaffected by the above: it still flattens into sRGB, which is what the pixel-exactness
    /// assertions elsewhere depend on.
    func testFlattenLeavesAnSRGBCaptureInSRGB() throws {
        let base = try makeFixtureImage(width: 64, height: 48)
        let flat = try XCTUnwrap(flatten(base: base, annotations: []))
        XCTAssertEqual(flat.colorSpace?.name, CGColorSpace.sRGB)
    }

    /// The guard on "usable": the flatten's bitmap layout is RGBA, so a base in a space that is not
    /// RGB at all cannot be matched and has to fall back rather than fail. A screen capture is never
    /// greyscale, but `flatten` is a free function and this is what keeps the fallback honest.
    func testFlattenFallsBackToRGBForANonRGBBase() throws {
        let grey = try XCTUnwrap(CGColorSpace(name: CGColorSpace.genericGrayGamma2_2))
        let base = try makeFixture(width: 64, height: 48, in: grey, alpha: .none)
        XCTAssertEqual(base.colorSpace?.model, .monochrome, "The fixture itself must be greyscale")

        let flat = try XCTUnwrap(flatten(base: base, annotations: []),
                                 "A greyscale base must still flatten to something")
        XCTAssertEqual(flat.colorSpace?.model, .rgb)
    }

    // MARK: - Concurrent saves

    /// Two editor windows saving in the same second must leave two files.
    ///
    /// The name carries a 1-second timestamp, so simultaneous saves collide by construction. The
    /// uniquifier used to answer that with `fileExists` and then write some microseconds later —
    /// justified by an in-flight guard that is per *window*, not per app — so both saves saw the
    /// name free, both took it, and `.atomic` made the loss silent: the second rename replaced the
    /// first file while the user was told twice that a screenshot had been saved. The reservation is
    /// `O_CREAT | O_EXCL` now, which the kernel cannot hand to two callers.
    ///
    /// Each image is given its own width, so the check is not merely "N files exist" but "no file
    /// holds another save's picture" — an overwrite would leave a width missing and one duplicated.
    func testConcurrentSavesInTheSameSecondNeverOverwriteEachOther() throws {
        defaults.set(Self.saveFormatKey, SettingsStore.ImageFormat.png.rawValue)

        let widths = Array(64..<72)
        let images = try widths.map { try makeFixtureImage(width: $0, height: 40) }

        // Hoisted out of `self` deliberately, and not because the compiler insists —
        // `concurrentPerform`'s closure is non-escaping and *not* `@Sendable`, so capturing the test
        // case would compile fine. The point is that the body below really does run on several
        // threads at once, and `saveFolder` is a mutable `URL!` property of an `XCTestCase`, which
        // is not a thread-safe object: reading (and force-unwrapping) it from each thread is a race
        // the checker cannot see. Resolving it once here makes the folder a plain value.
        let folder = saveFolder!
        let collector = ConcurrentURLs()
        // `concurrentPerform` rather than a `TaskGroup`: it puts the calls on real, separate threads
        // at genuinely the same moment, which is the whole point — a cooperative pool is free to
        // serialize them, and a serialized run passes against the old code too.
        DispatchQueue.concurrentPerform(iterations: images.count) { index in
            guard let url = Exporter.save(images[index], to: folder, scale: 1.0) else { return }
            collector.add(url)
        }

        let saved = collector.all
        XCTAssertEqual(saved.count, images.count, "Every save must report a file it wrote")
        XCTAssertEqual(Set(saved).count, images.count, "…and no two of them may be the same file")

        let onDisk = try FileManager.default
            .contentsOfDirectory(at: saveFolder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "png" }
        XCTAssertEqual(onDisk.count, images.count, "\(images.count) saves, \(images.count) files")

        let writtenWidths = try onDisk.map { url -> Int in
            try XCTUnwrap(pixelSize(ofEncodedImage: try Data(contentsOf: url)),
                          "\(url.lastPathComponent) did not decode").width
        }
        XCTAssertEqual(Set(writtenWidths), Set(widths),
                       "Each save's own picture survived — none was overwritten by another's")
    }

    // MARK: - Copy

    /// ⌘C ignores the format preference by design: the pasteboard is read by other applications and
    /// PNG is the image flavour all of them accept (see `Exporter.copyToPasteboard`). Asserted with
    /// the preference set to AVIF, since a copy that quietly followed it is exactly the regression
    /// this guards.
    func testCopyPutsPNGOnThePasteboardEvenWhenTheSaveFormatIsNot() async throws {
        defaults.set(Self.saveFormatKey, SettingsStore.ImageFormat.avif.rawValue)
        let image = try makeFixtureImage(width: Self.fixtureWidth, height: Self.fixtureHeight)

        NSPasteboard.general.clearContents()
        let copied = await Exporter.copyToPasteboard(image, scale: Self.fixtureScale)
        XCTAssertTrue(copied, "Copy should succeed")

        let data = try XCTUnwrap(
            NSPasteboard.general.data(forType: .png),
            "Copy must offer the PNG pasteboard type"
        )
        // The PNG signature, not just the pasteboard type: `setData(_:forType:)` will happily label
        // any bytes `.png`, so the declared type alone would not catch a copy that started
        // following the preference.
        XCTAssertEqual(Array(data.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A],
                       "The pasteboard bytes must actually be a PNG")
    }

    // MARK: - Helpers

    /// What the concurrent saves reported back. A `@Sendable` closure cannot append to a captured
    /// `var`, and the concurrency is the point of the test, so the collector is a locked box.
    private final class ConcurrentURLs: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []

        func add(_ url: URL) {
            lock.lock()
            urls.append(url)
            lock.unlock()
        }

        var all: [URL] {
            lock.lock()
            defer { lock.unlock() }
            return urls
        }
    }

    /// A solid fixture in a chosen colour space — `makeFixtureImage` is sRGB-only, and the flatten
    /// assertions above are entirely about what colour space comes out the other side.
    private func makeFixture(
        width: Int,
        height: Int,
        in colorSpace: CGColorSpace,
        alpha: CGImageAlphaInfo
    ) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: alpha.rawValue
        ), "Could not build a fixture context in \(colorSpace)")
        context.setFillColor(gray: 0.5, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage(), "The fixture context produced no image")
    }

    private func decodeImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// The image redrawn into a known 8-bit sRGB RGBA buffer, so two `CGImage`s that may differ in
    /// layout or colour space are compared on their actual pixels.
    private func rgbaBytes(of image: CGImage) -> [UInt8]? {
        let width = image.width
        let height = image.height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let drawn: Bool = buffer.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? buffer : nil
    }
}
