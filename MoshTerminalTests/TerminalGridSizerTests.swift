import UIKit
import XCTest
@testable import MoshTerminal

final class TerminalGridSizerTests: XCTestCase {
    @MainActor
    func testViewportAndFontChangesUseSwiftTermGrid() async {
        let controller = TerminalSessionController()
        let view = StableTerminalView(
            frame: .zero,
            font: UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        )
        view.terminalDelegate = controller
        controller.attach(view: view)
        let container = TerminalViewportContainerUIKitView()
        container.attach(terminalView: view)
        // Keyboard and safe area guides only resolve inside a window. Keep it larger than every tested
        // size so the device's own safe area never reaches the container.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1400, height: 1400))
        window.addSubview(container)
        window.isHidden = false
        defer { window.isHidden = true }

        func checkGrid() {
            let cell = view.caretFrame.size
            guard cell.width > 0, cell.height > 0 else {
                XCTFail("Missing SwiftTerm cell dimensions")
                return
            }
            let terminal = view.getTerminal()
            XCTAssertEqual(terminal.cols, Int(view.bounds.width / cell.width))
            XCTAssertEqual(terminal.rows, Int(view.bounds.height / cell.height))
            XCTAssertEqual(controller.currentSize, TerminalSize(cols: terminal.cols, rows: terminal.rows))
        }

        for size in [CGSize(width: 390, height: 844), CGSize(width: 951, height: 669),
                     CGSize(width: 951, height: 369), CGSize(width: 390, height: 844)] {
            container.frame.size = size
            container.layoutIfNeeded()
            view.layoutIfNeeded()
            XCTAssertEqual(view.bounds.size, size)
            checkGrid()
        }

        view.font = UIFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        container.setNeedsLayout()
        container.layoutIfNeeded()
        view.layoutIfNeeded()
        // SwiftTerm queues the font resize notification on the main queue.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        checkGrid()
    }

    /// Outside a window the keyboard layout guide has no position, as after returning from the background.
    @MainActor
    func testTerminalFillsItsContainerWithoutAKeyboardGuide() {
        let view = StableTerminalView(
            frame: .zero,
            font: UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        )
        let container = TerminalViewportContainerUIKitView(frame: CGRect(x: 0, y: 0, width: 402, height: 374))
        container.attach(terminalView: view)
        container.layoutIfNeeded()
        XCTAssertEqual(view.frame, container.bounds)
    }

    /// As when the keyboard returns with the app: a bottom safe area must not lift the keys out of their row.
    @MainActor
    func testKeyRowIgnoresBottomSafeArea() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.additionalSafeAreaInsets.bottom = 34
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }

        let row = TerminalAccessoryHostingView(controller: TerminalSessionController())
        let height = TerminalAccessoryLayout.accessoryHeight
        row.frame = CGRect(x: 0, y: window.bounds.height - height, width: window.bounds.width, height: height)
        controller.view.addSubview(row)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        func scrollView(in view: UIView) -> UIScrollView? {
            (view as? UIScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
        }
        let keys = try XCTUnwrap(scrollView(in: row))
        let frame = keys.convert(keys.bounds, to: row)
        XCTAssertGreaterThanOrEqual(frame.minY, 0)
        XCTAssertLessThanOrEqual(frame.maxY, height)
    }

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
