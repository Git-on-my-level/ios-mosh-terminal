import SwiftTerm
import UIKit

/// Prevents SwiftTerm from resizing to a zero/super-tiny grid during view removal.
/// This avoids buffer reflow artifacts like stray characters when navigating away and back.
final class StableTerminalView: TerminalUIKitView {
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

    private func shouldIgnore(size: CGSize) -> Bool {
        let metrics = TerminalGridSizer.metrics(for: font)
        return size.width < 2 * metrics.cellWidth || size.height < 2 * metrics.cellHeight
    }
}
