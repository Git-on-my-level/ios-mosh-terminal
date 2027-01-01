import SwiftTerm
import UIKit

/// Prevents SwiftTerm from resizing to a zero/super-tiny grid during view removal.
/// This avoids buffer reflow artifacts like stray characters when navigating away and back.
final class StableTerminalView: TerminalUIKitView {
    private var lastLayoutSize: CGSize?
    private var lastLayoutFont: UIFont?

    override var bounds: CGRect {
        get { super.bounds }
        set {
            guard !shouldIgnore(size: newValue.size) else { return }
            super.bounds = newValue
        }
    }

    override var frame: CGRect {
        get { super.frame }
        set {
            guard !shouldIgnore(size: newValue.size) else { return }
            super.frame = newValue
        }
    }

    func updateGridForLayout() {
        let size = bounds.size
        guard size != lastLayoutSize || font != lastLayoutFont else { return }
        guard !shouldIgnore(size: size) else { return }
        lastLayoutSize = size
        lastLayoutFont = font
        let grid = TerminalGridSizer.gridSize(availableSize: size, font: font)

        // SwiftTerm normally resizes during frame changes. Reconcile only if it
        // missed a layout change, without the soft reset in TerminalView.resize.
        let terminal = getTerminal()
        if terminal.cols != grid.cols || terminal.rows != grid.rows {
            terminal.resize(cols: grid.cols, rows: grid.rows)
            sizeChanged(source: terminal)
            setNeedsDisplay(bounds)
        }
        if let controller = terminalDelegate as? TerminalSessionController, controller.currentSize != grid {
            controller.sizeChanged(source: self, newCols: grid.cols, newRows: grid.rows)
        }
    }

    private func shouldIgnore(size: CGSize) -> Bool {
        let metrics = TerminalGridSizer.metrics(for: font)
        return size.width < 2 * metrics.cellWidth || size.height < 2 * metrics.cellHeight
    }
}
