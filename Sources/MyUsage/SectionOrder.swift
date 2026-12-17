import CoreGraphics
import Foundation

/// Pure ordering and vertical drag-and-drop swap math for top-level popover sections.
///
/// Keeps section ordering deterministic across app upgrades (new providers append cleanly, unknown saved IDs
/// are dropped, duplicates are collapsed) and provides oscillation-free midpoint swap math for ``PopoverView``
/// and unit tests.
enum SectionOrder {
    /// Section identifier for CodeRabbit (matches `ProviderModel.id` conventions for the other sections).
    static let codeRabbitID = "coderabbit"
    /// Section identifier for the independent CodeRabbit CLI panel (`coderabbit usage --agent`).
    static let codeRabbitCLIID = CodeRabbitCLIUsage.text.logName

    /// Default vertical order of sections in a fresh installation.
    static let defaultIDs = [
        codeRabbitID,
        codeRabbitCLIID,
        ClaudeConsole.text.logName,
        MuseUsage.text.logName,
        AntigravityUsage.text.logName,
        VercelUsage.text.logName,
        OpenAIUsage.text.logName
    ]

    /// Reconciles a persisted section order against the currently available section IDs.
    ///
    /// Preserves the user's saved relative order for known sections (deduplicated), discards unknown IDs, and
    /// appends any newly introduced sections at the end in `available` order.
    static func reconcile(saved: [String], available: [String]) -> [String] {
        let valid = Set(available)
        var seen: Set<String> = []
        var result: [String] = []
        for id in saved where valid.contains(id) && seen.insert(id).inserted {
            result.append(id)
        }
        for id in available where seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    /// Moves `id` by `delta` (`-1` up, `+1` down) within `order`, returning the updated order if it moved.
    static func moved(id: String, by delta: Int, in order: [String]) -> [String] {
        guard delta != 0, let index = order.firstIndex(of: id) else { return order }
        let target = min(max(0, index + delta), order.count - 1)
        guard target != index else { return order }
        var copy = order
        let item = copy.remove(at: index)
        copy.insert(item, at: target)
        return copy
    }

    /// Computes the adjacent swap target index during a vertical drag gesture, or `nil` when no swap should occur.
    ///
    /// Compares `pointerY` against the immediate neighbor's vertical midpoint (`midY`). Because swapping two
    /// positive-height sections `(A, B)` places `B`'s midpoint strictly above `A + B/2` (moving down) and `A`'s
    /// midpoint strictly below `B + A/2` (moving up), the threshold cannot oscillate across heights of any ratio.
    ///
    /// - Parameters:
    ///   - draggingIndex: Current index of the dragged section in `order`.
    ///   - pointerY: Pointer Y coordinate in the sections container coordinate space.
    ///   - order: Current section ID order.
    ///   - frames: Measured section frames in the same coordinate space as `pointerY`.
    /// - Returns: `draggingIndex - 1` or `draggingIndex + 1` when a swap should trigger; otherwise `nil`.
    static func swapTargetIndex(
        draggingIndex: Int,
        pointerY: CGFloat,
        order: [String],
        frames: [String: CGRect]
    ) -> Int? {
        guard order.indices.contains(draggingIndex) else { return nil }
        // Moving upward past the previous neighbor's vertical midpoint.
        if draggingIndex > 0, let prevFrame = frames[order[draggingIndex - 1]], pointerY < prevFrame.midY {
            return draggingIndex - 1
        }
        // Moving downward past the next neighbor's vertical midpoint.
        if draggingIndex < order.count - 1, let nextFrame = frames[order[draggingIndex + 1]], pointerY > nextFrame.midY {
            return draggingIndex + 1
        }
        return nil
    }
}
