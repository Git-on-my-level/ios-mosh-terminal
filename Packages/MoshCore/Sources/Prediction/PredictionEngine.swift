import Foundation

final class PredictionEngine {
    // PredictionEngine maintains an overlay "prediction layer" on top of SwiftTerm.
    //
    // Key design points:
    // - We must never leak potentially sensitive input (e.g. passwords) via predictions.
    //   We do this by *epoch gating*: UI rendering only shows cells/cursors whose
    //   `tentativeUntilEpoch` matches `confirmedEpoch` (i.e. confirmed by echo).
    // - Internally, we still need to predict subsequent keystrokes accurately even when
    //   we are hiding tentative predictions. `currentPredictionStateModel()` returns the
    //   unfiltered active prediction state for this purpose.
    // - The prediction overlay is a separate view layered over the terminal; it cannot
    //   scroll/mutate the confirmed terminal buffer. Avoid making predictions that would
    //   visually "scroll" the overlay independently of SwiftTerm (see Enter handling).

    private enum Validity {
        case pending
        case correct
        case correctNoCredit
        case incorrectOrExpired
        case inactive
    }

    private enum Constants {
        static let initialSrttMillis: Int64 = 1000
        static let srttTriggerLow: Int64 = 20
        static let srttTriggerHigh: Int64 = 30
        static let flagTriggerLow: Int64 = 50
        static let flagTriggerHigh: Int64 = 80
        static let sendIntervalMin: Int64 = 20
        static let sendIntervalMax: Int64 = 250
        static let glitchThreshold: Int64 = 250
        static let glitchRepairCount: Int = 10
        static let glitchRepairMinInterval: Int64 = 150
        static let glitchFlagThreshold: Int64 = 5000
    }

    private let parser = UTF8ByteParser()
    private var overlayRows: [OverlayRowState] = []
    private var cursorPredictions: [CursorPrediction] = []
    private var activeCellPositions: Set<CellPosition> = []
    private var activeRowIndices: Set<Int> = []

    private var predictionEpoch = 0
    private var confirmedEpoch = 0

    /// When set, indicates an epoch that became tentative due to an unsupported/unknown
    /// user input sequence that did not produce any character predictions (e.g. Enter or
    /// an unhandled escape sequence). If we later observe confirmed server output, we can
    /// optionally promote this epoch so predictions resume immediately (without waiting for
    /// an echo confirmation).
    ///
    /// Note: If the user begins typing printable characters before that next output arrives,
    /// we mark the promotion as having character predictions. Promotion then requires
    /// discarding those unconfirmed predictions first, otherwise we'd leak input.
    private struct PendingOutputPromotion {
        var epoch: Int
        var hasCharacterPredictions: Bool
    }
    private var pendingOutputPromotion: PendingOutputPromotion?
    private var lastUserByte: UInt8?
    var displayPreference: PredictionDisplayPreference = .adaptive

    private var cols = 0
    private var rows = 0
    private var predictedCursorRow = 0
    private var predictedCursorCol = 0

    private var localFrameSent: Int64 = 0
    private var localFrameAcked: Int64 = 0
    private var echoAck: Int64 = 0
    private var srttMillis: Int64 = Constants.initialSrttMillis
    private var srttTrigger = false
    private var glitchTrigger = 0
    private var underlinePredictions = false
    private var lastQuickConfirmation: Int64 = 0
    private var lastConfirmedCursor: CursorPosition?

    private struct CursorPosition: Equatable {
        let row: Int
        let col: Int
    }

    func reset() {
        parser.reset()
        cursorPredictions.removeAll()
        activeCellPositions.removeAll()
        activeRowIndices.removeAll()
        overlayRows = makeEmptyRows()
        predictionEpoch = 0
        confirmedEpoch = 0
        pendingOutputPromotion = nil
        lastConfirmedCursor = nil
    }

    func updateNetworkSnapshot(_ snapshot: PredictionNetworkSnapshot) {
        localFrameSent = Int64(snapshot.lastSentStateNum)
        localFrameAcked = Int64(snapshot.lastAckedStateNum)
        echoAck = Int64(clamping: snapshot.echoAck)
        srttMillis = snapshot.srttMillis.map { Int64($0) } ?? Constants.initialSrttMillis
    }

    func newUserBytes(_ bytes: Data, displayGrid: DisplayGrid, nowMillis: Int64) {
        if displayPreference == .off {
            return
        }
        ensureGridSize(displayGrid)
        let actions = parser.feed(bytes)
        if let lastByte = bytes.last {
            lastUserByte = lastByte
        }

        if let lastCursor = cursorPredictions.last {
            predictedCursorRow = lastCursor.row
            predictedCursorCol = lastCursor.col
        } else {
            predictedCursorRow = displayGrid.cursorRow
            predictedCursorCol = displayGrid.cursorCol
        }

        for action in actions {
            switch action {
            case .print(let char, let width):
                pendingOutputPromotion?.hasCharacterPredictions = true
                guard width == 1 else {
                    becomeTentative(promoteOnNextOutput: true)
                    continue
                }
                applyPrintable(char: char, width: width, displayGrid: displayGrid, nowMillis: nowMillis)

            case .backspace:
                pendingOutputPromotion?.hasCharacterPredictions = true
                applyBackspace(displayGrid: displayGrid, nowMillis: nowMillis)

            case .carriageReturn:
                pendingOutputPromotion = nil
                applyCarriageReturn(nowMillis: nowMillis)

            case .lineFeed:
                pendingOutputPromotion = nil
                applyLineFeed(nowMillis: nowMillis)

            case .arrowLeft:
                applyArrowLeft(nowMillis: nowMillis)

            case .arrowRight:
                applyArrowRight(nowMillis: nowMillis)

            case .unknown:
                becomeTentative(promoteOnNextOutput: true)
            }
        }
    }

    func cull(confirmedGrid: DisplayGrid, nowMillis: Int64, didReceiveOutput: Bool) {
        if displayPreference == .off {
            return
        }

        let confirmedCursor = CursorPosition(row: confirmedGrid.cursorRow, col: confirmedGrid.cursorCol)
        let previousConfirmedCursor = lastConfirmedCursor

        if cols != confirmedGrid.cols || rows != confirmedGrid.rows {
            // iOS resizes are frequent (keyboard, rotation). A full reset here makes predicted
            // input disappear mid-typing. Keep existing epoch-gated state, but clamp it to
            // the new grid bounds so we don't render out of range.
            resizeGridPreservingState(
                newCols: confirmedGrid.cols,
                newRows: confirmedGrid.rows,
                confirmedCursor: confirmedCursor
            )
        }

        let sendInterval = currentSendIntervalMillis()
        if sendInterval > Constants.srttTriggerHigh {
            srttTrigger = true
        } else if srttTrigger && sendInterval <= Constants.srttTriggerLow && !hasActivePredictions() {
            srttTrigger = false
        }

        if sendInterval > Constants.flagTriggerHigh {
            underlinePredictions = true
        } else if sendInterval <= Constants.flagTriggerLow {
            underlinePredictions = false
        }

        if glitchTrigger > Constants.glitchRepairCount {
            underlinePredictions = true
        }

        var earlyConfirmedRows: Set<Int> = []
        var earlyConfirmedEpoch = confirmedEpoch
        for rowIndex in activeRowIndices {
            guard rowIndex < overlayRows.count else { continue }
            for cellIndex in overlayRows[rowIndex].cells.indices {
                var cell = overlayRows[rowIndex].cells[cellIndex]
                if echoAck < cell.expirationFrame,
                   cell.active,
                   !cell.unknown,
                   let replacement = cell.replacement,
                   replacement != .blank {
                    let current = confirmedGrid.cell(atRow: rowIndex, col: cell.col)
                    if current != replacement,
                       !cell.originalContents.contains(where: { $0 == current }) {
                        // The confirmed terminal wrote something unexpected into a pending prediction cell
                        // (common when the next prompt arrives after the user has started typing).
                        // Kill the epoch early to avoid getting stuck waiting for an echo that can never match.
                        if cell.tentativeUntilEpoch > confirmedEpoch, displayPreference != .experimental {
                            killEpoch(epoch: cell.tentativeUntilEpoch, confirmedGrid: confirmedGrid, nowMillis: nowMillis)
                            return
                        }
                        if displayPreference != .experimental {
                            reset()
                            return
                        }
                    }
                    if current == replacement,
                       !cell.originalContents.contains(where: { $0 == replacement }) {
                        earlyConfirmedRows.insert(rowIndex)
                        if cell.tentativeUntilEpoch > earlyConfirmedEpoch {
                            earlyConfirmedEpoch = cell.tentativeUntilEpoch
                        }
                        if nowMillis - cell.predictionTime < Constants.glitchThreshold,
                           glitchTrigger > 0,
                           nowMillis - Constants.glitchRepairMinInterval >= lastQuickConfirmation {
                            glitchTrigger -= 1
                            lastQuickConfirmation = nowMillis
                        }
                        resetCell(&cell, row: rowIndex)
                        overlayRows[rowIndex].cells[cellIndex] = cell
                        continue
                    }
                }
                switch cellValidity(cell, row: rowIndex, confirmedGrid: confirmedGrid) {
                case .incorrectOrExpired:
                    if cell.tentativeUntilEpoch > confirmedEpoch {
                        if displayPreference == .experimental {
                            resetCell(&cell, row: rowIndex)
                        } else {
                            killEpoch(epoch: cell.tentativeUntilEpoch, confirmedGrid: confirmedGrid, nowMillis: nowMillis)
                            return
                        }
                    } else {
                        if displayPreference == .experimental {
                            resetCell(&cell, row: rowIndex)
                        } else {
                            reset()
                            return
                        }
                    }

                case .correct:
                    if cell.tentativeUntilEpoch > confirmedEpoch {
                        confirmedEpoch = cell.tentativeUntilEpoch
                    }

                    if nowMillis - cell.predictionTime < Constants.glitchThreshold,
                       glitchTrigger > 0,
                       nowMillis - Constants.glitchRepairMinInterval >= lastQuickConfirmation {
                        glitchTrigger -= 1
                        lastQuickConfirmation = nowMillis
                    }

                    resetCell(&cell, row: rowIndex)

                case .correctNoCredit:
                    resetCell(&cell, row: rowIndex)

                case .pending:
                    let age = nowMillis - cell.predictionTime
                    if age >= Constants.glitchFlagThreshold {
                        glitchTrigger = Constants.glitchRepairCount * 2
                    } else if age >= Constants.glitchThreshold, glitchTrigger < Constants.glitchRepairCount {
                        glitchTrigger = Constants.glitchRepairCount
                    }

                case .inactive:
                    break
                }
                overlayRows[rowIndex].cells[cellIndex] = cell
            }
        }
        
        if earlyConfirmedEpoch > confirmedEpoch {
            confirmedEpoch = earlyConfirmedEpoch
        }

        if !earlyConfirmedRows.isEmpty {
            for rowIndex in earlyConfirmedRows {
                guard rowIndex < overlayRows.count else { continue }
                for cellIndex in overlayRows[rowIndex].cells.indices {
                    if overlayRows[rowIndex].cells[cellIndex].active {
                        overlayRows[rowIndex].cells[cellIndex].tentativeUntilEpoch = confirmedEpoch
                    }
                }
            }
        }

        if let lastCursor = cursorPredictions.last,
           cursorValidity(lastCursor, confirmedGrid: confirmedGrid) == .incorrectOrExpired {
            if displayPreference == .experimental {
                cursorPredictions.removeAll()
            } else {
                reset()
                return
            }
        }

        cursorPredictions = cursorPredictions.filter {
            cursorValidity($0, confirmedGrid: confirmedGrid) == .pending
        }

        if let previousConfirmedCursor,
           previousConfirmedCursor != confirmedCursor,
           activeCellPositions.isEmpty,
           let lastCursorPrediction = cursorPredictions.last,
           (lastCursorPrediction.row != confirmedCursor.row || lastCursorPrediction.col != confirmedCursor.col) {
            // Confirmed output moved the cursor, but our pending cursor predictions no longer match.
            // Keeping them can misplace subsequent predictions (e.g. rendering at top-left).
            cursorPredictions.removeAll()
            predictedCursorRow = confirmedCursor.row
            predictedCursorCol = confirmedCursor.col
        }

        lastConfirmedCursor = confirmedCursor

        // If we became tentative due to an unknown input that produced no character predictions,
        // allow the next confirmed server output to "resync" and re-enable predictions immediately.
        if didReceiveOutput,
           let pending = pendingOutputPromotion,
           pending.epoch > confirmedEpoch {
            if activeCellPositions.isEmpty {
                confirmedEpoch = pending.epoch
                pendingOutputPromotion = nil
            } else if pending.hasCharacterPredictions {
                discardPredictions(atOrAfterEpoch: pending.epoch, confirmedGrid: confirmedGrid)
                if activeCellPositions.isEmpty {
                    confirmedEpoch = pending.epoch
                    pendingOutputPromotion = nil
                }
            }
        }
    }

    func currentRenderModel(confirmedGrid: DisplayGrid, nowMillis: Int64) -> PredictionRenderModel {
        let show = shouldShowPredictions()
        guard show else {
            return PredictionRenderModel()
        }

        let filteredRows = overlayRows.enumerated().map { index, row in
            let visibleCells = row.cells.filter { cell in
                cell.active && cell.tentativeUntilEpoch == confirmedEpoch
            }
            let hasVisibleCells = !visibleCells.isEmpty
            let visibleUnknown = row.unknownRow && hasVisibleCells
            return OverlayRowState(unknownRow: visibleUnknown, cells: visibleCells)
        }

        let visibleCursors = cursorPredictions.filter { $0.tentativeUntilEpoch == confirmedEpoch }

        return PredictionRenderModel(
            overlayRows: filteredRows,
            cursorPredictions: visibleCursors,
            showPredictions: show,
            underlinePredictions: underlinePredictions
        )
    }

    /// Returns an unfiltered model of the current prediction state (all active cells/cursors),
    /// regardless of epoch gating. This is used to predict subsequent keystrokes correctly,
    /// even when we intentionally hide tentative predictions from the UI (e.g. password prompts).
    func currentPredictionStateModel() -> PredictionRenderModel {
        let filteredRows = overlayRows.map { row in
            let activeCells = row.cells.filter { $0.active }
            let visibleUnknown = row.unknownRow && !activeCells.isEmpty
            return OverlayRowState(unknownRow: visibleUnknown, cells: activeCells)
        }
        return PredictionRenderModel(
            overlayRows: filteredRows,
            cursorPredictions: cursorPredictions,
            showPredictions: true,
            underlinePredictions: underlinePredictions
        )
    }

    var debugState: PredictionDebugState {
        PredictionDebugState(
            overlayRows: overlayRows,
            cursorPredictions: cursorPredictions,
            predictionEpoch: predictionEpoch,
            confirmedEpoch: confirmedEpoch,
            predictedCursorRow: predictedCursorRow,
            predictedCursorCol: predictedCursorCol,
            cols: cols,
            rows: rows
        )
    }

    var debugMetrics: PredictionDebugMetrics {
        PredictionDebugMetrics(
            sendIntervalMillis: currentSendIntervalMillis(),
            echoAck: echoAck,
            glitchTrigger: glitchTrigger,
            srttTrigger: srttTrigger,
            activePredictionCount: activeCellPositions.count + cursorPredictions.count
        )
    }

    private func applyPrintable(char: Character, width: Int, displayGrid: DisplayGrid, nowMillis: Int64) {
        normalizeCursorForPrint()

        if displayGrid.isInsertMode {
            shiftRowRight(rowIndex: predictedCursorRow, startCol: predictedCursorCol)
            markLastColumnUnknown(rowIndex: predictedCursorRow, nowMillis: nowMillis)
        }

        let replacement = DisplayCell(char: char, width: width)
        let original = [displayGrid.cell(atRow: predictedCursorRow, col: predictedCursorCol)]
        let cell = OverlayCellState(
            active: true,
            col: predictedCursorCol,
            replacement: replacement,
            unknown: false,
            originalContents: original,
            expirationFrame: localFrameSent + 1,
            predictionTime: nowMillis,
            tentativeUntilEpoch: predictionEpoch
        )
        upsertCell(row: predictedCursorRow, cell: cell)

        predictedCursorCol += width
        if predictedCursorCol >= cols {
            predictedCursorCol = 0
            predictedCursorRow += 1
            becomeTentative(promoteOnNextOutput: false)
            if predictedCursorRow >= rows {
                scrollOverlayUp()
                predictedCursorRow = max(rows - 1, 0)
            }
        }

        appendCursorPrediction(nowMillis: nowMillis)
    }

    private func applyBackspace(displayGrid: DisplayGrid, nowMillis: Int64) {
        if predictedCursorCol > 0 {
            predictedCursorCol -= 1
        } else {
            appendCursorPrediction(nowMillis: nowMillis)
            return
        }

        let deleteRow = predictedCursorRow
        let deleteCol = predictedCursorCol
        let deleteCell = displayGrid.cell(atRow: deleteRow, col: deleteCol)
        let rightCell: DisplayCell = {
            let rightCol = deleteCol + 1
            guard rightCol >= 0, rightCol < cols else { return .blank }
            return displayGrid.cell(atRow: deleteRow, col: rightCol)
        }()
        let isEndOfLineDelete = deleteCell != .blank && rightCell == .blank

        let hadPredictions = !overlayRows[predictedCursorRow].cells.isEmpty
        shiftRowLeft(rowIndex: deleteRow, startCol: deleteCol)

        if isEndOfLineDelete {
            // Make backspace feel responsive by erasing the deleted character immediately.
            // We only do this at end-of-line to avoid "shifting" semantics mid-line.
            let cell = OverlayCellState(
                active: true,
                col: deleteCol,
                replacement: .blank,
                unknown: false,
                originalContents: [deleteCell],
                expirationFrame: localFrameSent + 1,
                predictionTime: nowMillis,
                tentativeUntilEpoch: predictionEpoch
            )
            upsertCell(row: deleteRow, cell: cell)
        } else {
            // Mark last column unknown if we had existing predictions or the confirmed cell is blank.
            if hadPredictions || deleteCell == .blank {
                markLastColumnUnknown(rowIndex: deleteRow, nowMillis: nowMillis)
            } else {
                markCellUnknown(rowIndex: deleteRow, col: deleteCol, nowMillis: nowMillis)
            }
        }
        appendCursorPrediction(nowMillis: nowMillis)
    }

    private func applyCarriageReturn(nowMillis: Int64) {
        predictedCursorCol = 0
        predictedCursorRow += 1
        if predictedCursorRow >= rows {
            // Do not "predict-scroll" the overlay on Enter. SwiftTerm will scroll the confirmed
            // buffer when output arrives, but the overlay cannot scroll it immediately.
            // Predict-scrolling here causes the submitted command line to clip into the row above
            // until the next confirmed refresh.
            predictedCursorRow = max(rows - 1, 0)
        }
        // Pressing Enter is usually followed by confirmed server output (prompt + command output).
        // Promote this epoch as soon as any output arrives so predictions stay responsive on the next line
        // even if echo acks are delayed.
        becomeTentative(promoteOnNextOutput: true)
        appendCursorPrediction(nowMillis: nowMillis)
    }

    private func applyLineFeed(nowMillis: Int64) {
        predictedCursorRow += 1
        if predictedCursorRow >= rows {
            // Same rationale as carriage return: do not predict-scroll.
            predictedCursorRow = max(rows - 1, 0)
        }
        // Like carriage return, line feed usually precedes confirmed output.
        becomeTentative(promoteOnNextOutput: true)
        appendCursorPrediction(nowMillis: nowMillis)
    }

    private func applyArrowLeft(nowMillis: Int64) {
        if predictedCursorCol > 0 {
            predictedCursorCol -= 1
        }
        appendCursorPrediction(nowMillis: nowMillis)
    }

    private func applyArrowRight(nowMillis: Int64) {
        if predictedCursorCol < cols - 1 {
            predictedCursorCol += 1
        }
        appendCursorPrediction(nowMillis: nowMillis)
    }

    private func appendCursorPrediction(nowMillis: Int64) {
        let prediction = CursorPrediction(
            row: predictedCursorRow,
            col: predictedCursorCol,
            expirationFrame: localFrameSent + 1,
            predictionTime: nowMillis,
            tentativeUntilEpoch: predictionEpoch
        )
        cursorPredictions.append(prediction)
    }

    private func normalizeCursorForPrint() {
        if predictedCursorCol >= cols {
            predictedCursorCol = 0
            predictedCursorRow += 1
            becomeTentative(promoteOnNextOutput: false)
        }
        if predictedCursorRow >= rows {
            scrollOverlayUp()
            predictedCursorRow = max(rows - 1, 0)
        }
    }

    private func shiftRowRight(rowIndex: Int, startCol: Int) {
        guard rowIndex >= 0, rowIndex < overlayRows.count else { return }
        var shifted: [OverlayCellState] = []
        for var cell in overlayRows[rowIndex].cells {
            if cell.col >= startCol {
                cell.col += 1
            }
            if cell.col < cols {
                shifted.append(cell)
            }
        }
        overlayRows[rowIndex].cells = shifted
        rebuildActivePositionsForRow(rowIndex)
    }

    private func shiftRowLeft(rowIndex: Int, startCol: Int) {
        guard rowIndex >= 0, rowIndex < overlayRows.count else { return }
        var shifted: [OverlayCellState] = []
        for var cell in overlayRows[rowIndex].cells {
            if cell.col > startCol {
                cell.col -= 1
            } else if cell.col == startCol {
                continue
            }
            if cell.col >= 0 && cell.col < cols {
                shifted.append(cell)
            }
        }
        overlayRows[rowIndex].cells = shifted
        rebuildActivePositionsForRow(rowIndex)
    }

    private func markLastColumnUnknown(rowIndex: Int, nowMillis: Int64) {
        guard cols > 0 else { return }
        let lastCol = cols - 1
        let cell = OverlayCellState(
            active: true,
            col: lastCol,
            replacement: nil,
            unknown: true,
            originalContents: [],
            expirationFrame: localFrameSent + 1,
            predictionTime: nowMillis,
            tentativeUntilEpoch: predictionEpoch
        )
        upsertCell(row: rowIndex, cell: cell)
    }

    private func markCellUnknown(rowIndex: Int, col: Int, nowMillis: Int64) {
        let cell = OverlayCellState(
            active: true,
            col: col,
            replacement: nil,
            unknown: true,
            originalContents: [],
            expirationFrame: localFrameSent + 1,
            predictionTime: nowMillis,
            tentativeUntilEpoch: predictionEpoch
        )
        upsertCell(row: rowIndex, cell: cell)
    }

    private func rebuildActivePositionsForRow(_ rowIndex: Int) {
        activeCellPositions = activeCellPositions.filter { $0.row != rowIndex }
        var hasActiveCells = false
        for cell in overlayRows[rowIndex].cells where cell.active {
            activeCellPositions.insert(CellPosition(row: rowIndex, col: cell.col))
            hasActiveCells = true
        }
        if hasActiveCells {
            activeRowIndices.insert(rowIndex)
        } else {
            activeRowIndices.remove(rowIndex)
        }
    }

    private func upsertCell(row: Int, cell: OverlayCellState) {
        guard row >= 0, row < overlayRows.count else { return }
        var rowState = overlayRows[row]
        if let index = rowState.cells.firstIndex(where: { $0.col == cell.col }) {
            let oldCell = rowState.cells[index]
            if !oldCell.active {
                activeCellPositions.remove(CellPosition(row: row, col: cell.col))
            }
            rowState.cells[index] = cell
        } else {
            rowState.cells.append(cell)
        }
        if cell.active {
            activeCellPositions.insert(CellPosition(row: row, col: cell.col))
            activeRowIndices.insert(row)
        }
        overlayRows[row] = rowState
    }

    private func scrollOverlayUp() {
        guard rows > 0 else { return }
        if overlayRows.isEmpty {
            overlayRows = makeEmptyRows()
            return
        }
        overlayRows.removeFirst()
        overlayRows.append(OverlayRowState(unknownRow: false, cells: []))
        if !activeRowIndices.isEmpty || !activeCellPositions.isEmpty || !cursorPredictions.isEmpty {
            var shiftedRowIndices: Set<Int> = []
            for row in activeRowIndices {
                if row > 0 {
                    shiftedRowIndices.insert(row - 1)
                }
            }
            activeRowIndices = shiftedRowIndices

            var shiftedPositions: Set<CellPosition> = []
            for pos in activeCellPositions {
                if pos.row > 0 {
                    shiftedPositions.insert(CellPosition(row: pos.row - 1, col: pos.col))
                }
            }
            activeCellPositions = shiftedPositions

            cursorPredictions = cursorPredictions.compactMap { prediction in
                guard prediction.row > 0 else {
                    return nil
                }
                return CursorPrediction(
                    row: prediction.row - 1,
                    col: prediction.col,
                    expirationFrame: prediction.expirationFrame,
                    predictionTime: prediction.predictionTime,
                    tentativeUntilEpoch: prediction.tentativeUntilEpoch
                )
            }
        }
    }

    private func ensureGridSize(_ displayGrid: DisplayGrid) {
        if cols != displayGrid.cols || rows != displayGrid.rows {
            cols = displayGrid.cols
            rows = displayGrid.rows
            overlayRows = makeEmptyRows()
        }
    }

    private func resizeGridPreservingState(newCols: Int, newRows: Int, confirmedCursor: CursorPosition) {
        cols = newCols
        rows = newRows

        if overlayRows.count != newRows {
            if overlayRows.count > newRows {
                overlayRows = Array(overlayRows.prefix(newRows))
            } else {
                overlayRows.append(contentsOf: repeatElement(OverlayRowState(unknownRow: false, cells: []), count: newRows - overlayRows.count))
            }
        }

        if cols > 0 {
            for rowIndex in overlayRows.indices {
                overlayRows[rowIndex].cells = overlayRows[rowIndex].cells.filter { cell in
                    cell.active && cell.col >= 0 && cell.col < cols
                }
            }
        } else {
            for rowIndex in overlayRows.indices {
                overlayRows[rowIndex].cells.removeAll(keepingCapacity: false)
            }
        }

        // Rebuild active indices/positions from the filtered overlay rows.
        activeCellPositions.removeAll(keepingCapacity: true)
        activeRowIndices.removeAll(keepingCapacity: true)
        for rowIndex in overlayRows.indices {
            var hasAny = false
            for cell in overlayRows[rowIndex].cells where cell.active {
                activeCellPositions.insert(CellPosition(row: rowIndex, col: cell.col))
                hasAny = true
            }
            if hasAny {
                activeRowIndices.insert(rowIndex)
            }
        }

        // Cursor predictions are cheap to regenerate; clamp/drop anything out of bounds.
        cursorPredictions = cursorPredictions.filter { pred in
            pred.row >= 0 && pred.row < rows && pred.col >= 0 && pred.col < cols
        }
        if predictedCursorRow < 0 || predictedCursorRow >= rows || predictedCursorCol < 0 || predictedCursorCol >= cols {
            predictedCursorRow = max(0, min(rows - 1, confirmedCursor.row))
            predictedCursorCol = max(0, min(cols - 1, confirmedCursor.col))
        }
    }

    private func makeEmptyRows() -> [OverlayRowState] {
        guard rows > 0 else { return [] }
        return (0..<rows).map { _ in OverlayRowState(unknownRow: false, cells: []) }
    }

    private func cellValidity(_ cell: OverlayCellState, row: Int, confirmedGrid: DisplayGrid) -> Validity {
        if !cell.active {
            return .inactive
        }
        if row >= confirmedGrid.rows || cell.col >= confirmedGrid.cols {
            return .incorrectOrExpired
        }
        if echoAck < cell.expirationFrame {
            return .pending
        }
        let current = confirmedGrid.cell(atRow: row, col: cell.col)
        if cell.unknown {
            return .correctNoCredit
        }
        guard let replacement = cell.replacement else {
            return .correctNoCredit
        }
        if replacement == .blank {
            return .correctNoCredit
        }
        if current == replacement {
            if cell.originalContents.contains(where: { $0 == replacement }) {
                return .correctNoCredit
            }
            return .correct
        }
        return .incorrectOrExpired
    }

    private func cursorValidity(_ prediction: CursorPrediction, confirmedGrid: DisplayGrid) -> Validity {
        if prediction.row >= confirmedGrid.rows || prediction.col >= confirmedGrid.cols {
            return .incorrectOrExpired
        }
        if echoAck >= prediction.expirationFrame {
            if confirmedGrid.cursorRow == prediction.row && confirmedGrid.cursorCol == prediction.col {
                return .correct
            }
            return .incorrectOrExpired
        }
        return .pending
    }

    private func resetCell(_ cell: inout OverlayCellState, row: Int) {
        if cell.active {
            activeCellPositions.remove(CellPosition(row: row, col: cell.col))
        }
        cell.active = false
        cell.replacement = nil
        cell.unknown = false
        cell.originalContents.removeAll()
        cell.expirationFrame = 0
        cell.predictionTime = 0
        if overlayRows.indices.contains(row) && overlayRows[row].cells.allSatisfy({ !$0.active }) {
            activeRowIndices.remove(row)
        }
    }

    private func killEpoch(epoch: Int, confirmedGrid: DisplayGrid, nowMillis: Int64) {
        cursorPredictions.removeAll { $0.tentativeUntilEpoch > epoch - 1 }

        predictedCursorRow = confirmedGrid.cursorRow
        predictedCursorCol = confirmedGrid.cursorCol
        let resetCursor = CursorPrediction(
            row: predictedCursorRow,
            col: predictedCursorCol,
            expirationFrame: localFrameSent + 1,
            predictionTime: nowMillis,
            tentativeUntilEpoch: predictionEpoch
        )
        cursorPredictions.append(resetCursor)

        for rowIndex in activeRowIndices {
            guard rowIndex < overlayRows.count else { continue }
            for cellIndex in overlayRows[rowIndex].cells.indices {
                if overlayRows[rowIndex].cells[cellIndex].tentativeUntilEpoch > epoch - 1 {
                    var cell = overlayRows[rowIndex].cells[cellIndex]
                    resetCell(&cell, row: rowIndex)
                    overlayRows[rowIndex].cells[cellIndex] = cell
                }
            }
        }

        becomeTentative(promoteOnNextOutput: false)
    }

    private func hasActivePredictions() -> Bool {
        if !cursorPredictions.isEmpty {
            return true
        }
        return !activeCellPositions.isEmpty
    }

    private func shouldShowPredictions() -> Bool {
        switch displayPreference {
        case .off:
            return false
        case .always, .experimental:
            return true
        case .adaptive:
            return srttTrigger || glitchTrigger > 0
        }
    }

    private func becomeTentative(promoteOnNextOutput: Bool) {
        predictionEpoch += 1
        if promoteOnNextOutput {
            pendingOutputPromotion = PendingOutputPromotion(epoch: predictionEpoch, hasCharacterPredictions: false)
        } else {
            pendingOutputPromotion = nil
        }
    }

    private func currentSendIntervalMillis() -> Int64 {
        let half = (srttMillis + 1) / 2
        return min(max(half, Constants.sendIntervalMin), Constants.sendIntervalMax)
    }

    private func discardPredictions(atOrAfterEpoch epoch: Int, confirmedGrid: DisplayGrid) {
        // Drop cursor predictions unconditionally. Keeping older cursor predictions can misplace
        // subsequent predictions after we intentionally discard hidden/unconfirmed input.
        cursorPredictions.removeAll()

        // Reset predicted cursor to the confirmed cursor to avoid "drifting" predictions after
        // we intentionally discard hidden/unconfirmed input.
        predictedCursorRow = confirmedGrid.cursorRow
        predictedCursorCol = confirmedGrid.cursorCol

        for rowIndex in Array(activeRowIndices) {
            guard rowIndex < overlayRows.count else { continue }
            for cellIndex in overlayRows[rowIndex].cells.indices {
                if overlayRows[rowIndex].cells[cellIndex].active,
                   overlayRows[rowIndex].cells[cellIndex].tentativeUntilEpoch >= epoch {
                    var cell = overlayRows[rowIndex].cells[cellIndex]
                    resetCell(&cell, row: rowIndex)
                    overlayRows[rowIndex].cells[cellIndex] = cell
                }
            }
        }
    }

}
