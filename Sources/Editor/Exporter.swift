import AppKit
import ImageIO
import os

/// Image encoding for copy and save. Both go through the same flattened `CGImage`, so the two
/// paths carry the same picture at the full native pixel dimensions — but not necessarily in the
/// same format: a save follows `SettingsStore.saveFormat`, a copy is always PNG (see
/// `copyToPasteboard`).
///
/// Nothing here touches the main thread on purpose — encoding and writing are the expensive half of
/// an export and run on a background thread (see `EditorWindowController.export`).
enum Exporter {
    /// Same subsystem as every other diagnostic in the app, its own category.
    ///
    /// An export used to fail completely silently: `save` swallowed every thrown error and every
    /// nil from the encoder, the editor turned that into a one-line "Save failed" alert, and the
    /// system log had nothing at all in it — so a report of "it stopped saving" was unactionable.
    /// The messages below are what `log stream --predicate 'subsystem == "app.shotsumo"'` shows
    /// when it happens again.
    ///
    /// The error text is logged `.public` because it is machinery, not the user; the destination
    /// path is left to the default redaction, because it is the opposite — a folder someone chose
    /// on their own disk, which the log has no business publishing to read the failure.
    private static let log = Logger(subsystem: "app.shotsumo", category: "export")

    /// Quality handed to the lossy codecs (AVIF, HEIC) as
    /// `kCGImageDestinationLossyCompressionQuality`. PNG never sees it.
    ///
    /// Measured on the five 2880×1800 App Store screenshots (issue #176): at 0.95 an AVIF is 5–13%
    /// of the same capture's PNG and a HEIC 25–30%, with the per-channel differences confined to
    /// text edges (worst case ≈ 90/255 on a single subpixel, PSNR 45–50 dB) and nothing separable
    /// by eye at 200%. Dropping to 0.90 saves roughly a third again and still looks identical, but
    /// 0.95 is the value with headroom, and a screenshot exists to be read.
    ///
    /// **Never pass 1.0 for AVIF.** ImageIO's AVIF encoder fails outright at exactly 1.0 —
    /// `CGImageDestinationFinalize` returns false and there is no data at all — while 0.99 encodes
    /// fine. Verified on macOS 26. HEIC accepts 1.0, but nothing here needs it.
    static let lossyQuality = 0.95

    /// Encodes `image` in `format`, stamped with the DPI implied by `scale`.
    ///
    /// One `CGImageDestination` for all three formats: the only things that vary are the type
    /// identifier and whether a lossy quality goes into the properties. This replaced
    /// `NSBitmapImageRep.representation(using: .png, properties:)`, which cannot be extended to
    /// cover the other two at all — `NSBitmapImageRep.FileType` has no HEIC or AVIF case. For PNG
    /// the swap is a no-op in every respect that matters: byte-for-byte the same size on the same
    /// captures, and the same DPI stamp, now written as explicit metadata rather than implied by
    /// `rep.size`.
    ///
    /// - Parameter scale: pixels per point of the source display, as reported by the capture
    ///   pipeline (`ScreenCapture.CapturedImage.scale`) — 2.057, not 2.0, in a scaled Retina mode.
    ///   Passed in explicitly by the caller rather than re-read from `NSScreen.main` here: the export
    ///   can run long after the capture, on a background thread, and the "main" screen at that moment
    ///   is not necessarily the one that was captured.
    static func encodedData(from image: CGImage, format: SettingsStore.ImageFormat, scale: CGFloat) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData,
            format.typeIdentifier as CFString,
            1,
            nil
        ) else {
            log.error("""
                export: no image destination format=\(format.rawValue, privacy: .public) \
                pixels=\(image.width, privacy: .public)x\(image.height, privacy: .public)
                """)
            return nil
        }

        // 72 dpi × scale — 144 dpi on a 2× capture, the same stamp the system `screencapture`
        // writes. Declaring plain 72 dpi is why ShotSumo files used to open "2× too large" next to
        // a system screenshot. All three formats carry the metadata and report it back on decode.
        let s = scale > 0 ? scale : 1.0
        var properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: 72.0 * Double(s),
            kCGImagePropertyDPIHeight: 72.0 * Double(s),
        ]
        if !format.isLossless {
            properties[kCGImageDestinationLossyCompressionQuality] = lossyQuality
        }

        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            log.error("""
                export: encode produced no data format=\(format.rawValue, privacy: .public) \
                pixels=\(image.width, privacy: .public)x\(image.height, privacy: .public) \
                quality=\(format.isLossless ? 1 : lossyQuality, privacy: .public)
                """)
            return nil
        }
        return output as Data
    }

    /// Puts the capture on the general pasteboard as **PNG**, whatever `SettingsStore.saveFormat`
    /// says.
    ///
    /// That inconsistency with ⌘S is deliberate, not an oversight waiting to be tidied up. The
    /// pasteboard is read by other applications, and `NSPasteboard.PasteboardType.png` is the image
    /// flavour all of them accept; there is no equivalent pasteboard type for AVIF or HEIC, so
    /// putting one there would mean a ⌘V that silently produces nothing in an app that cannot
    /// decode it. The format preference is about files that persist and get sent around — a
    /// clipboard is neither, and is overwritten by the next copy anyway.
    ///
    /// `async` because it straddles two thread requirements at once (issue #247). The encode above
    /// is deliberately left where `runExport` already runs it — off the main actor, alongside the
    /// flatten it follows — but `NSPasteboard` is an AppKit object with the ordinary AppKit
    /// thread-safety contract: it has to be touched from the main thread, full stop, so the write
    /// half hops back with `MainActor.run`. That hop also buys atomicity that a single window's own
    /// `isExporting` flag cannot: two editor windows can run ⌘C at the same moment, each isolated by
    /// its own `isExporting`, but both target the same `NSPasteboard.general` — the closure below
    /// runs to completion without suspending, so the main actor's serial executor is what stops one
    /// window's `clearContents()` from landing between the other's `clearContents()` and
    /// `setData(_:forType:)` and silently erasing the write it was about to make.
    ///
    /// The return value is `setData(_:forType:)`'s own `Bool`, not a hardcoded success — that was
    /// the actual defect: a failed pasteboard write (the pasteboard owner changed under us, the
    /// system clipboard is unavailable, …) used to be reported as "Copied" regardless.
    @discardableResult
    static func copyToPasteboard(_ image: CGImage, scale: CGFloat) async -> Bool {
        guard let data = encodedData(from: image, format: .png, scale: scale) else { return false }
        return await MainActor.run {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            return pasteboard.setData(data, forType: .png)
        }
    }

    /// The format a save actually writes, after the Pro gate (issue #344): AVIF and HEIC are
    /// `ProFeature.modernImageFormats`, but a persisted `saveFormat = .avif` can outlive the
    /// entitlement that earned it — a build where the format was free, a lapsed subscription, an
    /// unverified receipt that used to read as entitled — and none of those may turn ⌘S into a
    /// failure or a nag. `.png` always passes through unchanged; it needs nothing to check.
    ///
    /// Split out as a function of an explicit `isModernFormatAvailable`, defaulted to the live
    /// `EditorAccess` answer, rather than asking `EditorAccess` inline below — the same reason
    /// `AccessGate.access(hasSubscription:earlyInstall:)` is pulled out of its own live mirror:
    /// `Exporter`, like the rest of `Sources/Editor/`, may not import the purchase layer or write
    /// `#if PAID_SURFACE`, so this is what keeps the rule itself testable without one.
    static func effectiveFormat(
        _ requested: SettingsStore.ImageFormat,
        isModernFormatAvailable: Bool = EditorAccess.isAvailable(.modernImageFormats)
    ) -> SettingsStore.ImageFormat {
        requested == .png || isModernFormatAvailable ? requested : .png
    }

    /// Auto-save (no dialog) into `folder` as `ShotSumo_yyyy-MM-dd_HH-mm-ss.<ext>`, uniquified if
    /// that name is taken. Returns the URL actually written, or `nil` on any failure.
    ///
    /// `format` defaults to the stored preference, read at the call site the same way the
    /// timestamp in the filename is read at the moment of the save. There is deliberately no
    /// per-save format prompt anywhere on this path: ⌘S stays one keystroke (issue #176).
    @discardableResult
    static func save(
        _ image: CGImage,
        to folder: URL,
        scale: CGFloat,
        format: SettingsStore.ImageFormat = SettingsStore.saveFormat
    ) -> URL? {
        let format = effectiveFormat(format)
        guard let data = encodedData(from: image, format: format, scale: scale) else { return nil }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard let url = reserveURL(in: folder, filename: SettingsStore.makeFilename(format: format))
            else { return nil }
            do {
                // `.atomic` writes to a temp sibling and renames it over the reservation, so a crash
                // or a kill mid-write can never leave a truncated file at `url` — the name is
                // already ours by then, and `rename(2)` replaces its contents in one step.
                try data.write(to: url, options: .atomic)
            } catch {
                // The reservation is a real (empty) file. A failed write must not leave that behind
                // for the user to find and for the next save to skip over.
                try? FileManager.default.removeItem(at: url)
                throw error
            }
            return url
        } catch {
            log.error("""
                export: save failed format=\(format.rawValue, privacy: .public) \
                folder=\(folder.path) error=\(String(describing: error), privacy: .public)
                """)
            return nil
        }
    }

    /// Claims the first free name for `filename` in `folder` — `Name.ext`, else `Name_2.ext`,
    /// `Name_3.ext`, … — by **creating** it, and returns the URL it now owns.
    ///
    /// The extension is whatever `filename` already carries, so this follows the chosen format
    /// without knowing anything about formats. Filesystem uniquing lives here rather than in
    /// `SettingsStore.makeFilename`, which owns the naming *policy* and knows nothing about the
    /// destination folder.
    ///
    /// **Why it creates the file instead of asking whether one exists.** The timestamped name has
    /// 1-second resolution, so a double ⌘S or two editor windows saving together land on the same
    /// name. This used to be a `fileExists` check followed some microseconds later by a write, and
    /// the previous comment here justified the gap by saying ShotSumo's own exports are serialized
    /// by the editor's in-flight guard — which was wrong: that guard (`isExporting`) is per window.
    /// Two editors saving in the same second both saw the name free, both wrote it, and `.atomic`
    /// made the loss silent — the second rename simply replaced the first file, with the user
    /// having been told twice that a screenshot was saved.
    ///
    /// `O_CREAT | O_EXCL` closes that: the kernel either creates the file or fails with `EEXIST`,
    /// with no window in between, and it holds against another process as well as another thread —
    /// which `FileManager.createFile(atPath:contents:attributes:)` would not, since it truncates an
    /// existing file rather than refusing. The descriptor is closed immediately: what is wanted is
    /// the name, and the caller's `.atomic` write renames the real bytes over the empty placeholder.
    ///
    /// The one thing this gives up: a process killed between the reservation and the write leaves a
    /// 0-byte file behind, where the old check-then-write would have left nothing. That is the right
    /// side of the trade — an empty file the next save skips over costs a name, while the collision
    /// it replaces cost a screenshot.
    ///
    /// Returns `nil` — rather than overwriting something — when the folder cannot be written at all,
    /// or after 999 collisions in a single second, which is not a real save pattern.
    private static func reserveURL(in folder: URL, filename: String) -> URL? {
        let first = folder.appendingPathComponent(filename)
        let stem = first.deletingPathExtension().lastPathComponent
        let ext = first.pathExtension

        for n in 1...999 {
            let candidate: URL
            if n == 1 {
                candidate = first
            } else if ext.isEmpty {
                candidate = folder.appendingPathComponent("\(stem)_\(n)")
            } else {
                candidate = folder.appendingPathComponent("\(stem)_\(n).\(ext)")
            }

            // 0o644 is what `Data.write` would have produced; the process umask trims it as usual.
            //
            // `errno` is read *inside* the closure, immediately after `open`, and carried out with
            // the descriptor: it is thread-local but not call-local, so any libc call the compiler
            // or Foundation makes between the closure returning and the branch below — releasing
            // the path buffer is itself one — is free to overwrite it, and the `EEXIST` test would
            // then be reading someone else's failure. `EINVAL` stands in for a path that has no
            // filesystem representation at all, which is not a collision either way.
            let attempt = candidate.withUnsafeFileSystemRepresentation { path -> (fd: Int32, err: Int32) in
                guard let path else { return (fd: -1, err: EINVAL) }
                let fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
                return (fd: fd, err: fd >= 0 ? 0 : errno)
            }
            if attempt.fd >= 0 {
                close(attempt.fd)
                return candidate
            }
            // Taken by an earlier save (or by a directory of that name) — try the next number.
            // Anything else is a real failure of the folder itself and will not improve with one.
            guard attempt.err == EEXIST else {
                let failure = String(cString: strerror(attempt.err))
                log.error("""
                    export: could not create \(candidate.lastPathComponent, privacy: .public) \
                    in folder=\(folder.path) error=\(failure, privacy: .public)
                    """)
                return nil
            }
        }

        log.error("export: 999 name collisions in folder=\(folder.path) — giving up rather than overwriting")
        return nil
    }
}
