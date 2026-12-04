import Darwin
import Foundation

/// The running process's **physical memory footprint** — the one number worth asserting on in a
/// soak, and the same one Xcode's memory gauge and `footprint(1)` report.
///
/// `TASK_VM_INFO`'s `phys_footprint` is what macOS itself charges an app for: dirty anonymous
/// memory plus its share of IOKit and compressed pages, with clean file-backed pages left out. The
/// alternatives are all worse here:
///
///   * `resident_size` counts clean, file-backed pages the kernel can evict for free, so it moves
///     with system-wide page-cache pressure rather than with what this process allocated — a soak
///     reading it would report growth caused by another app.
///   * `virtual_size` is meaningless on a 64-bit address space: a single `CGImage` maps far more
///     than it dirties.
///   * A Swift-side allocation counter would only see Swift's own allocations, and almost
///     everything at risk in this app is a `CGImage`, an `NSWindow` backing store or a Core Image
///     intermediate — none of which passes through the Swift allocator.
enum Footprint {

    /// Bytes, or `nil` if the kernel refuses the query.
    ///
    /// It does not refuse it for the calling task, so `nil` is not a case any caller has to handle
    /// meaningfully — the optional exists so that a failure surfaces as a test failure rather than
    /// as an invented number, which is the one outcome a memory test must never produce.
    static func bytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard status == KERN_SUCCESS else { return nil }
        return UInt64(info.phys_footprint)
    }

    /// Bytes as mebibytes — the unit every number in the soak report is printed in.
    static func megabytes(_ bytes: UInt64) -> Double {
        Double(bytes) / (1024 * 1024)
    }
}
