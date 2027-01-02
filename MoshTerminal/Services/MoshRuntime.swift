import Darwin
import Foundation
import MoshClientCore
import Prediction

final class PredictionNetworkSnapshotStore: @unchecked Sendable {
    private let lock = NSLock()
    private var _snapshot = PredictionNetworkSnapshot(
        lastSentStateNum: 0,
        lastAckedStateNum: 0,
        echoAck: 0,
        srttMillis: nil
    )

    func setLastSent(_ value: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        _snapshot = PredictionNetworkSnapshot(
            lastSentStateNum: value,
            lastAckedStateNum: _snapshot.lastAckedStateNum,
            echoAck: _snapshot.echoAck,
            srttMillis: _snapshot.srttMillis
        )
    }

    func setLastAcked(_ value: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        _snapshot = PredictionNetworkSnapshot(
            lastSentStateNum: _snapshot.lastSentStateNum,
            lastAckedStateNum: value,
            echoAck: _snapshot.echoAck,
            srttMillis: _snapshot.srttMillis
        )
    }

    func setEchoAck(_ value: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        _snapshot = PredictionNetworkSnapshot(
            lastSentStateNum: _snapshot.lastSentStateNum,
            lastAckedStateNum: _snapshot.lastAckedStateNum,
            echoAck: value,
            srttMillis: _snapshot.srttMillis
        )
    }

    func setSrtt(_ value: UInt64?) {
        lock.lock()
        defer { lock.unlock() }
        _snapshot = PredictionNetworkSnapshot(
            lastSentStateNum: _snapshot.lastSentStateNum,
            lastAckedStateNum: _snapshot.lastAckedStateNum,
            echoAck: _snapshot.echoAck,
            srttMillis: value
        )
    }

    func snapshot() -> PredictionNetworkSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return _snapshot
    }
}

actor MoshRuntime: PredictionNetworkSnapshotProviding {
    enum Event: Sendable {
        case connected
        case disconnected
        case failed(MoshEngineError)
    }

    struct Configuration: Sendable {
        struct LivenessPolicy: Sendable {
            /// Disconnect if we have seen no inbound UDP packets for this long.
            var inboundSilenceMillis: UInt64 = 15_000
            /// Allow extra idle time before disconnecting if no network errors are observed.
            var idleGraceMillis: UInt64 = 30_000
            /// Fail the session after this many consecutive corrupted packets.
            var corruptPacketThreshold: Int = 6
            /// Fail the session after this many consecutive UDP unreachable send errors.
            var unreachableSendThreshold: Int = 3
        }

        var mtu: Int = 1400
        var socketFactory: @Sendable (String, UInt16) throws -> DatagramSocket = { host, port in
            try RoamingDatagramSocket(host: host, port: port)
        }
        var idleTickSleepMillis: UInt64 = 250
        var keepaliveIntervalMillis: UInt64 = TransportSender.Constants.keepaliveIntervalMillis
        var livenessPolicy: LivenessPolicy = LivenessPolicy()
    }

    /// Transport state kept across `stop()`. Restarting from zero would reuse nonces under the same key,
    /// and the server ignores packets numbered below ones it has already seen.
    private struct ParkedSession {
        let serverHost: String
        let udpPort: UInt16
        let key: String
        let framing: TransportFraming
        let sender: TransportSender
        let receiver: TransportReceiver

        func matches(serverHost: String, udpPort: UInt16, key: String) -> Bool {
            self.serverHost == serverHost && self.udpPort == udpPort && self.key == key
        }
    }

    private enum State {
        case idle
        case running
        case stopping
    }

    var onOutput: (@Sendable (Data) -> Void)?
    var onRemoteResize: (@Sendable (TerminalSize) -> Void)?
    var onEvent: (@Sendable (Event) -> Void)?
    var onEchoAck: (@Sendable (UInt64) -> Void)?

    private let configuration: Configuration
    private var state: State = .idle
    private var socket: DatagramSocket?
    private var framing: TransportFraming?
    private var sender: TransportSender?
    private var receiver: TransportReceiver?
    private var receiveTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var tickSleepTask: Task<Void, Never>?
    private var parkedSession: ParkedSession?
    private var lastKey: String?
    private var hasEmittedConnected = false
    private var lastSize: TerminalSize?
    private var lastHeardMillis: UInt64?
    private var lastRoundtripSuccessMillis: UInt64?
    private var consecutiveCorruptPackets: Int = 0
    private var consecutiveUnreachableSends: Int = 0
    private nonisolated let predictionNetworkStore = PredictionNetworkSnapshotStore()
#if DEBUG
    private var debugLogger: DebugLogProviding?
#endif

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
#if DEBUG
        self.debugLogger = DebugLogger.shared
#endif
    }

    func setHandlers(
        onOutput: (@Sendable (Data) -> Void)?,
        onRemoteResize: (@Sendable (TerminalSize) -> Void)?,
        onEvent: (@Sendable (Event) -> Void)?,
        onEchoAck: (@Sendable (UInt64) -> Void)?
    ) async {
        self.onOutput = onOutput
        self.onRemoteResize = onRemoteResize
        self.onEvent = onEvent
        self.onEchoAck = onEchoAck
    }

    func start(serverHost: String, udpPort: UInt16, key: String, initialSize: TerminalSize) async throws {
        guard state == .idle else { return }

        let session: ParkedSession
        if let parkedSession, parkedSession.matches(serverHost: serverHost, udpPort: udpPort, key: key) {
            session = parkedSession
        } else {
            guard key != lastKey else {
                throw MoshEngineError.startFailed(message: "This session has ended.")
            }
            session = try makeSession(serverHost: serverHost, udpPort: udpPort, key: key)
        }
        let socket = try configuration.socketFactory(serverHost, udpPort)

        state = .running
        parkedSession = session
        lastKey = key
        hasEmittedConnected = false
        lastSize = initialSize
        lastHeardMillis = Clock.nowMillis()
        lastRoundtripSuccessMillis = nil
        consecutiveCorruptPackets = 0
        consecutiveUnreachableSends = 0

        session.sender.setConnected(true, nowMillis: Clock.nowMillis())
        session.sender.currentState.append(.resize(cols: initialSize.cols, rows: initialSize.rows))

        self.socket = socket
        self.framing = session.framing
        self.sender = session.sender
        self.receiver = session.receiver

        receiveTask = Task { [weak self] in
            await self?.runReceiveLoop()
        }
        tickTask = Task { [weak self] in
            await self?.runTickLoop()
        }
    }

    private func makeSession(serverHost: String, udpPort: UInt16, key: String) throws -> ParkedSession {
        let sessionKey = try SessionKey.decode(key)
        let ocbSession = try OCBSession(key16: sessionKey)
        let packetCodec = OCBPacketCodec(session: ocbSession)
        let framing = TransportFraming(packetCodec: packetCodec)
        let sender = TransportSender(keepaliveIntervalMillis: configuration.keepaliveIntervalMillis)

        // The receiver only calls these from `runReceiveLoop`, so they already run on this actor. Spawning a
        // task per event would let terminal output arrive out of order.
        let outputHandler: (Data) -> Void = { [weak self] data in
            self?.assumeIsolated { $0.emitOutput(data) }
        }
        let resizeHandler: (Int, Int) -> Void = { [weak self] cols, rows in
            self?.assumeIsolated { $0.emitRemoteResize(cols: cols, rows: rows) }
        }
#if DEBUG
        let debugLogger = self.debugLogger
#endif
        let echoAckUpdateHandler: (UInt64) -> Void = { [predictionNetworkStore] value in
            predictionNetworkStore.setEchoAck(value)
#if DEBUG
            let event = PredictionDebugEvent(kind: .echoAckUpdate(value: value), timestamp: Clock.nowMillis())
            debugLogger?.logPredictionEvent(event)
#endif
        }
        let echoAckStandaloneHandler: (UInt64) -> Void = { [weak self] value in
            self?.assumeIsolated { $0.emitEchoAck(value) }
        }
        let receiver = TransportReceiver(
            transportSender: sender,
            hostApplier: HostDiffApplier(
                onTerminalOutput: outputHandler,
                onResize: resizeHandler,
                onEchoAckUpdate: echoAckUpdateHandler,
                onEchoAckStandalone: echoAckStandaloneHandler
            ),
            onDisconnect: { [weak self] in
                Task { await self?.handleRemoteDisconnect() }
            }
        )

        return ParkedSession(
            serverHost: serverHost,
            udpPort: udpPort,
            key: key,
            framing: framing,
            sender: sender,
            receiver: receiver
        )
    }

    func sendInput(_ data: Data) async {
        guard state == .running, !data.isEmpty else { return }
        sender?.currentState.append(.keystroke(data))
        wakeTickLoop()
    }

    func resize(cols: Int, rows: Int) async {
        let size = TerminalSize(cols: cols, rows: rows)
        lastSize = size
        guard state == .running else { return }
        sender?.currentState.append(.resize(cols: cols, rows: rows))
        wakeTickLoop()
    }

    func stop() async {
        await stopInternal(reason: .user)
    }

    func debugSnapshot(nowMillis: UInt64 = Clock.nowMillis()) -> MoshEngineDebugSnapshot {
        let lastHeardAge = lastHeardMillis.map { nowMillis >= $0 ? nowMillis - $0 : 0 }
        let sendInterval = sender?.debugSendIntervalMillis(nowMillis: nowMillis)
        let rto = sender?.debugRtoMillis
        let port = (socket as? DatagramSocketPortProviding)?.localPort
        let normalizedPort: UInt16? = (port == 0) ? nil : port
        return MoshEngineDebugSnapshot(
            lastHeardAgeMillis: lastHeardAge,
            sendIntervalMillis: sendInterval,
            rtoMillis: rto,
            localPort: normalizedPort,
            consecutiveUnreachableSends: consecutiveUnreachableSends
        )
    }

    nonisolated func predictionNetworkSnapshot() -> PredictionNetworkSnapshot {
        return predictionNetworkStore.snapshot()
    }

    private enum StopReason {
        case user
        case remote
        case failure
        case integrityFailure
        case liveness
    }

    private func stopInternal(reason: StopReason) async {
        guard state == .running else { return }
        state = .stopping

        receiveTask?.cancel()
        tickTask?.cancel()
        receiveTask = nil
        tickTask = nil
        wakeTickLoop()
        socket?.close()
        socket = nil
        framing = nil
        sender = nil
        receiver = nil
        if reason == .remote || reason == .integrityFailure {
            parkedSession = nil
        }
        state = .idle

        if reason == .remote || reason == .liveness {
#if DEBUG
            let reasonString: String
            switch reason {
            case .remote:
                reasonString = "remote"
            case .liveness:
                reasonString = "liveness timeout"
            default:
                reasonString = "unknown"
            }
            logLivenessEvent(.disconnected(reason: reasonString))
#endif
            emitEvent(.disconnected)
        }
    }

    private func runReceiveLoop() async {
        guard let socket else { return }
        while !Task.isCancelled {
            do {
                let datagram = try await socket.receive()
                let now = Clock.nowMillis()
                lastHeardMillis = now
                guard let instruction = try framing?.processInboundDatagram(datagram) else {
                    continue
                }
                let previousAck = sender?.lastAckedStateNumPublic ?? 0
                try receiver?.process(instruction, nowMillis: now)
                let currentAck = sender?.lastAckedStateNumPublic ?? previousAck
                if currentAck > previousAck {
                    lastRoundtripSuccessMillis = now
                    predictionNetworkStore.setLastAcked(currentAck)
                }
                consecutiveCorruptPackets = 0
                wakeTickLoop()
                if !hasEmittedConnected {
                    hasEmittedConnected = true
#if DEBUG
                    logLivenessEvent(.connected)
#endif
                    emitEvent(.connected)
                }
            } catch {
                if Task.isCancelled || state != .running {
                    break
                }
                let now = Clock.nowMillis()
                if shouldCountCorrupt(error) {
                    consecutiveCorruptPackets += 1
#if DEBUG
                    logLivenessEvent(.corruptPacket(consecutiveCount: consecutiveCorruptPackets))
#endif
                    if consecutiveCorruptPackets >= configuration.livenessPolicy.corruptPacketThreshold {
#if DEBUG
                        logLivenessEvent(.failed(error: "Integrity failure"))
#endif
                        emitEvent(.failed(.integrityFailure))
                        await stopInternal(reason: .integrityFailure)
                        break
                    }
                    lastHeardMillis = now
                    continue
                }

#if DEBUG
                logLivenessEvent(.failed(error: error.localizedDescription))
#endif
                emitEvent(.failed(.startFailed(message: error.localizedDescription)))
                await stopInternal(reason: .failure)
                break
            }
        }
    }

    private func runTickLoop() async {
        while !Task.isCancelled {
            guard state == .running else { break }
            if await checkLiveness() {
                break
            }
            let now = Clock.nowMillis()
            let wait = sender?.waitTime(nowMillis: now) ?? Int.max
            let sleepMillis: UInt64
            if wait == Int.max {
                sleepMillis = configuration.idleTickSleepMillis
            } else {
                sleepMillis = UInt64(max(0, wait))
            }

            if sleepMillis > 0 {
                await sleepUntilWoken(millis: sleepMillis)
                if Task.isCancelled { break }
            }

            guard let sender, let framing, let socket else { break }
            let tickNow = Clock.nowMillis()
            let instructions = sender.tick(nowMillis: tickNow)
            
            predictionNetworkStore.setLastSent(sender.lastSentStateNumPublic)
            if let srtt = sender.srttMillisPublic {
                predictionNetworkStore.setSrtt(srtt)
            }
            
#if DEBUG
            let snap = predictionNetworkStore.snapshot()
            let event = PredictionDebugEvent(
                kind: .networkSnapshot(
                    lastSentStateNum: snap.lastSentStateNum,
                    lastAckedStateNum: snap.lastAckedStateNum,
                    echoAck: snap.echoAck,
                    srttMillis: snap.srttMillis
                ),
                timestamp: Clock.nowMillis()
            )
            debugLogger?.logPredictionEvent(event)
#endif
            
            if instructions.isEmpty {
                continue
            }

            for instruction in instructions {
                do {
                    let datagrams = try framing.makeOutboundDatagrams(
                        instruction: instruction,
                        mtu: configuration.mtu
                    )
                    for datagram in datagrams {
                        try socket.send(datagram)
                        consecutiveUnreachableSends = 0
                    }
#if DEBUG
                    if instruction.diff.isEmpty && instruction.newNum == 0 {
                        logLivenessEvent(.keepaliveSent)
                    }
#endif
                } catch {
                    if Task.isCancelled || state != .running {
                        return
                    }
                    if let failure = handleSendError(error) {
                        emitEvent(.failed(failure))
                        await stopInternal(reason: .failure)
                        return
                    }
                }
            }
        }
    }

    /// The next deadline can be seconds away, so new input and new acks must cut the sleep short.
    private func sleepUntilWoken(millis: UInt64) async {
        let sleep = Task { _ = try? await Task.sleep(nanoseconds: millis * 1_000_000) }
        tickSleepTask = sleep
        await withTaskCancellationHandler {
            await sleep.value
        } onCancel: {
            sleep.cancel()
        }
    }

    private func wakeTickLoop() {
        tickSleepTask?.cancel()
        tickSleepTask = nil
    }

    private func emitOutput(_ data: Data) {
        onOutput?(data)
    }

    private func emitRemoteResize(cols: Int, rows: Int) {
        let size = TerminalSize(cols: cols, rows: rows)
        lastSize = size
        onRemoteResize?(size)
    }

    private func emitEchoAck(_ value: UInt64) {
        onEchoAck?(value)
    }

    private func emitEvent(_ event: Event) {
        onEvent?(event)
    }

    private func handleRemoteDisconnect() async {
        guard state == .running else { return }
        await stopInternal(reason: .remote)
    }

    private func checkLiveness() async -> Bool {
        guard state == .running else { return true }
        let now = Clock.nowMillis()
        if let lastHeardMillis {
            let silenceDeadline = lastHeardMillis &+ configuration.livenessPolicy.inboundSilenceMillis
            if now > silenceDeadline {
                let lastHeardAge = now &- lastHeardMillis
                let graceDeadline = silenceDeadline &+ configuration.livenessPolicy.idleGraceMillis
#if DEBUG
                logLivenessEvent(.livenessCheck(lastHeardAge: lastHeardAge, consecutiveUnreachable: consecutiveUnreachableSends))
#endif
                if consecutiveUnreachableSends > 0 || now > graceDeadline {
                    await stopInternal(reason: .liveness)
                    return true
                }
            }
        }
        return false
    }

    private func shouldCountCorrupt(_ error: Error) -> Bool {
        switch error {
        case is PacketCodecError,
             is OCBSessionError,
             is TransportFramingError,
             is FragmentError,
             is FragmentAssemblyError,
             is ZlibCodecError,
             is ProtoCodecError,
             is TransportReceiveError:
            return true
        default:
            return false
        }
    }

    private func handleSendError(_ error: Error) -> MoshEngineError? {
        if let socketError = error as? DatagramSocketError {
            if case .sendFailed(let errno) = socketError {
                if isTransientErrno(errno) {
                    // Same as a lost datagram: the sender retransmits it.
                    return nil
                }
                if isUnreachableErrno(errno) {
                    consecutiveUnreachableSends += 1
#if DEBUG
                    logLivenessEvent(.unreachableSend(consecutiveCount: consecutiveUnreachableSends))
#endif
                    if consecutiveUnreachableSends >= configuration.livenessPolicy.unreachableSendThreshold {
                        return .udpUnreachable
                    }
                    return nil
                }
            }
        }
        return .startFailed(message: error.localizedDescription)
    }

    private func isTransientErrno(_ value: Int32) -> Bool {
        [EAGAIN, EWOULDBLOCK, ENOBUFS, EINTR].contains(value)
    }

    private func isUnreachableErrno(_ value: Int32) -> Bool {
        switch value {
        case ENETUNREACH, EHOSTUNREACH, ENETDOWN, EHOSTDOWN, EADDRNOTAVAIL:
            return true
        default:
            return false
        }
    }
}

#if DEBUG
extension MoshRuntime {
    private func logLivenessEvent(_ kind: LivenessDebugEvent.Kind) {
        let event = LivenessDebugEvent(kind: kind, timestamp: Clock.nowMillis())
        debugLogger?.logLivenessEvent(event)
    }
}
#endif
