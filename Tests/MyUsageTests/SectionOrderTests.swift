import CoreGraphics
import XCTest
@testable import MyUsage

/// Verifies top-level popover section ordering, oscillation-free vertical drag-and-drop midpoint swap math,
/// and `PopoverAppearance` persistence across launches.
final class SectionOrderTests: XCTestCase {
    private let allSeven = ["coderabbit", "coderabbit_cli", "claude_console", "muse", "antigravity", "vercel", "openai"]

    // MARK: Pure Reconciliation & Movement

    // Value: protects=SectionOrder.defaultIDs lists all seven top-level sections with OpenAI appended last;
    //   fails_when=a provider ID is missing or out of default order; why_new=OpenAI provider (#83);
    //   seam=none; no_claim=none
    func testDefaultIDsListsAllSevenProvidersWithOpenAILast() {
        // Assert
        XCTAssertEqual(SectionOrder.defaultIDs, allSeven)
    }

    func testReconcilePreservesSavedOrderDeduplicatesDropsUnknownAndAppendsNewProviders() {
        // Arrange
        let saved = ["vercel", "unknown_old", "muse", "vercel", "coderabbit"]

        // Act
        let reconciled = SectionOrder.reconcile(saved: saved, available: allSeven)

        // Assert
        XCTAssertEqual(reconciled, ["vercel", "muse", "coderabbit", "coderabbit_cli", "claude_console", "antigravity", "openai"])
    }

    func testMovedShiftsOneStepAndClampsAtBoundaries() {
        // Arrange
        let order = ["coderabbit", "claude_console", "vercel"]

        // Act
        let upFromMiddle = SectionOrder.moved(id: "claude_console", by: -1, in: order)
        let downFromMiddle = SectionOrder.moved(id: "claude_console", by: 1, in: order)
        let upAtTop = SectionOrder.moved(id: "coderabbit", by: -1, in: order)
        let downAtBottom = SectionOrder.moved(id: "vercel", by: 1, in: order)
        let missing = SectionOrder.moved(id: "muse", by: 1, in: order)

        // Assert
        XCTAssertEqual(upFromMiddle, ["claude_console", "coderabbit", "vercel"])
        XCTAssertEqual(downFromMiddle, ["coderabbit", "vercel", "claude_console"])
        XCTAssertEqual(upAtTop, order)
        XCTAssertEqual(downAtBottom, order)
        XCTAssertEqual(missing, order)
    }

    // MARK: Oscillation-Free Midpoint Swap Math

    func testSwapTargetNeverOscillatesWhenDraggingTallSectionPastShortSectionOrViceVersa() {
        // Arrange: Tall section A (height 320) above short section B (height 80).
        let beforeSwap = ["a", "b"]
        let framesBefore: [String: CGRect] = [
            "a": CGRect(x: 0, y: 0, width: 350, height: 320),
            "b": CGRect(x: 0, y: 320, width: 350, height: 80) // midY = 360
        ]

        // Act 1: pointer crosses B's midY (361 > 360) -> triggers swap to index 1.
        let swapDown = SectionOrder.swapTargetIndex(draggingIndex: 0, pointerY: 361, order: beforeSwap, frames: framesBefore)

        // After swap: B is at [0..80] (midY = 40), A is at [80..400]. Pointer stays at 361.
        let afterSwap = ["b", "a"]
        let framesAfter: [String: CGRect] = [
            "b": CGRect(x: 0, y: 0, width: 350, height: 80),    // midY = 40
            "a": CGRect(x: 0, y: 80, width: 350, height: 320)
        ]
        let stationaryAfterDown = SectionOrder.swapTargetIndex(
            draggingIndex: 1, pointerY: 361, order: afterSwap, frames: framesAfter
        )

        // Act 2: dragging short section B up past tall section A (midY = 160).
        let shortBelowTall = ["a", "b"]
        let framesReverse: [String: CGRect] = [
            "a": CGRect(x: 0, y: 0, width: 350, height: 320),   // midY = 160
            "b": CGRect(x: 0, y: 320, width: 350, height: 80)
        ]
        let swapUp = SectionOrder.swapTargetIndex(draggingIndex: 1, pointerY: 159, order: shortBelowTall, frames: framesReverse)
        // After swap: B is at [0..80], A is at [80..400] (midY = 240). Pointer stays at 159 (< 240).
        let framesAfterUp: [String: CGRect] = [
            "b": CGRect(x: 0, y: 0, width: 350, height: 80),
            "a": CGRect(x: 0, y: 80, width: 350, height: 320)   // midY = 240
        ]
        let stationaryAfterUp = SectionOrder.swapTargetIndex(
            draggingIndex: 0, pointerY: 159, order: ["b", "a"], frames: framesAfterUp
        )

        // Assert: swaps trigger once and NEVER bounce back while pointer is stationary.
        XCTAssertEqual(swapDown, 1)
        XCTAssertNil(stationaryAfterDown)
        XCTAssertEqual(swapUp, 0)
        XCTAssertNil(stationaryAfterUp)
    }

    // MARK: PopoverAppearance Persistence

    @MainActor func testCustomSectionOrderPersistsAcrossRelaunchAndResetsToDefault() {
        // Arrange
        let defaults = isolatedDefaults()
        let first = PopoverAppearance(defaults: defaults)

        // Act
        XCTAssertFalse(first.hasCustomSectionOrder(available: allSeven))
        first.moveSection("vercel", by: -1, available: allSeven)
        first.swapSections(from: 0, to: 3, available: allSeven)
        let relaunched = PopoverAppearance(defaults: defaults)
        let savedOrder = relaunched.orderedSections(available: allSeven)
        let wasCustom = relaunched.hasCustomSectionOrder(available: allSeven)

        relaunched.resetSectionOrder(available: allSeven)
        let afterReset = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertTrue(wasCustom)
        XCTAssertEqual(savedOrder, ["muse", "coderabbit_cli", "claude_console", "coderabbit", "vercel", "antigravity", "openai"])
        XCTAssertEqual(afterReset.orderedSections(available: allSeven), allSeven)
        XCTAssertFalse(afterReset.hasCustomSectionOrder(available: allSeven))
    }
}
