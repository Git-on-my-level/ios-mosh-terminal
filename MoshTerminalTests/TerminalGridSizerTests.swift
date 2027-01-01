import UIKit
import XCTest
@testable import MoshTerminal

final class TerminalGridSizerTests: XCTestCase {
    func testGridSizeFloorsToWholeCellsAndMinimum2x2() {
        // Use a font with stable metrics; we don't assert exact numbers from CoreText,
        // only the flooring/minimum behavior.
        let font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let metrics = TerminalGridSizer.metrics(for: font)

        // Make an available size that is just under 2 cells in each dimension.
        let underTwoCols = (metrics.cellWidth * 2) - 0.1
        let underTwoRows = (metrics.cellHeight * 2) - 0.1
        let size = CGSize(width: underTwoCols, height: underTwoRows)

        let grid = TerminalGridSizer.gridSize(availableSize: size, font: font)
        XCTAssertEqual(grid.cols, 2)
        XCTAssertEqual(grid.rows, 2)
    }

    func testDuoFoldedUnfoldedAndRotatedViewports() {
        let font = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let metrics = TerminalGridSizer.metrics(for: font)
        // Sample terminal bounds in points, with a hypothetical 64 pt side rail.
        let folded = CGSize(width: 390 - 64, height: 844)
        let unfolded = CGSize(width: 951, height: 669)
        let detail = CGSize(width: (951 - 64) / 2, height: 669)
        let rotated = CGSize(width: 669, height: 951)

        for size in [folded, unfolded, detail, rotated] {
            let grid = TerminalGridSizer.gridSize(availableSize: size, font: font)
            XCTAssertEqual(grid.cols, Int(size.width / metrics.cellWidth))
            XCTAssertEqual(grid.rows, Int(size.height / metrics.cellHeight))
        }

        let outerGrid = TerminalGridSizer.gridSize(availableSize: folded, font: font)
        let detailGrid = TerminalGridSizer.gridSize(availableSize: detail, font: font)
        XCTAssertGreaterThan(detailGrid.cols, outerGrid.cols)
        XCTAssertLessThan(detailGrid.rows, outerGrid.rows)
    }

    func testDuoSideInsetAndKeyboardReduceIndependentAxes() {
        let font = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let full = CGSize(width: 951, height: 669)
        let inset = CGSize(width: full.width - 64, height: full.height)
        let typing = CGSize(width: inset.width, height: inset.height - 300 - TerminalAccessoryLayout.accessoryHeight)
        let fullGrid = TerminalGridSizer.gridSize(availableSize: full, font: font)
        let insetGrid = TerminalGridSizer.gridSize(availableSize: inset, font: font)
        let typingGrid = TerminalGridSizer.gridSize(availableSize: typing, font: font)

        XCTAssertLessThan(insetGrid.cols, fullGrid.cols)
        XCTAssertEqual(insetGrid.rows, fullGrid.rows)
        XCTAssertEqual(typingGrid.cols, insetGrid.cols)
        XCTAssertLessThan(typingGrid.rows, insetGrid.rows)
    }

    func testAccessoryHeightReducesRows() {
        let font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let metrics = TerminalGridSizer.metrics(for: font)

        let baseHeight = metrics.cellHeight * 10
        let baseSize = CGSize(width: metrics.cellWidth * 40, height: baseHeight)
        let baseGrid = TerminalGridSizer.gridSize(availableSize: baseSize, font: font)

        let reducedSize = CGSize(width: baseSize.width, height: baseSize.height - (metrics.cellHeight * 2))
        let reducedGrid = TerminalGridSizer.gridSize(availableSize: reducedSize, font: font)

        XCTAssertEqual(baseGrid.cols, reducedGrid.cols)
        XCTAssertTrue(reducedGrid.rows <= baseGrid.rows - 1)
    }
}
