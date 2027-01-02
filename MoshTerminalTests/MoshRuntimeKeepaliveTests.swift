import Foundation
import XCTest
@testable import MoshClientCore
@testable import MoshTerminal

final class MoshRuntimeKeepaliveTests: XCTestCase {
    func testRuntimeKeepsAliveDuringIdle() async throws {
        let key = "AAAAAAAAAAAAAAAAAAAAAA"
        let sessionKey = try SessionKey.decode(key)
        let server = try MockMoshServer(sessionKey: sessionKey)
        let socket = MockMoshDatagramSocket(server: server)

        var config = MoshRuntime.Configuration()
        config.socketFactory = { _, _ in socket }
        config.idleTickSleepMillis = 10
        config.keepaliveIntervalMillis = 50
        config.livenessPolicy.inboundSilenceMillis = 200
        config.livenessPolicy.idleGraceMillis = 0

        let runtime = MoshRuntime(configuration: config)
        let connected = expectation(description: "connected")
        let disconnected = expectation(description: "disconnected")
        disconnected.isInverted = true
        let failed = expectation(description: "failed")
        failed.isInverted = true

        await runtime.setHandlers(onOutput: nil, onRemoteResize: nil, onEvent: { event in
            switch event {
            case .connected:
                connected.fulfill()
            case .disconnected:
                disconnected.fulfill()
            case .failed:
                failed.fulfill()
            }
        }, onEchoAck: nil)

        try await runtime.start(
            serverHost: "127.0.0.1",
            udpPort: 60000,
            key: key,
            initialSize: TerminalSize(cols: 80, rows: 24)
        )

        let connectedResult = await XCTWaiter().fulfillment(of: [connected], timeout: 1.0)
        XCTAssertEqual(connectedResult, .completed)

        let idleResult = await XCTWaiter().fulfillment(of: [disconnected, failed], timeout: 0.5)
        XCTAssertEqual(idleResult, .completed)

        await runtime.stop()
    }

    func testInputIsSentWithoutWaitingForTheNextKeepalive() async throws {
        let server = try makeServer()
        let runtime = try await startRuntime(sockets: [MockMoshDatagramSocket(server: server)])
        try await Task.sleep(nanoseconds: 300_000_000)

        let sent = expectation(description: "keystroke reached server")
        server.onDiff = { _ in sent.fulfill() }
        await runtime.sendInput(Data("a".utf8))

        // The next scheduled send is 5 seconds away.
        await fulfillment(of: [sent], timeout: 2)
        await runtime.stop()
    }

    func testFullSendBufferDoesNotEndTheSession() async throws {
        let server = try makeServer()
        let socket = MockMoshDatagramSocket(server: server)
        socket.failNextSends(with: [ENOBUFS, EAGAIN])
        let connected = expectation(description: "connected after retransmit")
        let failed = expectation(description: "failed")
        failed.isInverted = true
        let runtime = try await startRuntime(sockets: [socket], onEvent: { event in
            switch event {
            case .connected: connected.fulfill()
            case .failed: failed.fulfill()
            case .disconnected: break
            }
        })

        await fulfillment(of: [connected, failed], timeout: 2)
        await runtime.stop()
    }

    func testRestartContinuesTheSessionWithoutReusingNonces() async throws {
        let server = try makeServer()
        let first = MockMoshDatagramSocket(server: server)
        let second = MockMoshDatagramSocket(server: server)
        let runtime = try await startRuntime(sockets: [first, second])
        try await Task.sleep(nanoseconds: 300_000_000)
        await runtime.stop()
        try await start(runtime)
        try await Task.sleep(nanoseconds: 300_000_000)
        await runtime.stop()

        XCTAssertFalse(first.sentNonces.isEmpty)
        let resumed = try XCTUnwrap(second.sentNonces.first)
        XCTAssertTrue(first.sentNonces.allSatisfy { $0.lexicographicallyPrecedes(resumed) })
    }

    func testSessionEndedByTheServerCannotRestartWithItsKey() async throws {
        let server = try makeServer()
        let ended = expectation(description: "server ended session")
        let runtime = try await startRuntime(
            sockets: [MockMoshDatagramSocket(server: server), MockMoshDatagramSocket(server: server)],
            onEvent: { if case .disconnected = $0 { ended.fulfill() } }
        )
        server.reply = { _ in TransportInstruction(protocolVersion: 2, newNum: .max) }
        await runtime.sendInput(Data("exit".utf8))
        await fulfillment(of: [ended], timeout: 5)

        do {
            try await start(runtime)
            XCTFail("Reusing the key would repeat nonces.")
        } catch {}
    }

    func testOutputKeepsServerOrder() async throws {
        let chunks = (0..<500).map { Data("\($0);".utf8) }
        var diff = ProtoWriter()
        for chunk in chunks {
            var bytes = ProtoWriter()
            bytes.writeKey(fieldNumber: 4, wireType: 2)
            bytes.writeLengthDelimited(chunk)
            var instruction = ProtoWriter()
            instruction.writeKey(fieldNumber: 2, wireType: 2)
            instruction.writeLengthDelimited(bytes.data)
            diff.writeKey(fieldNumber: 1, wireType: 2)
            diff.writeLengthDelimited(instruction.data)
        }
        let server = try makeServer()
        let payload = diff.data
        server.reply = { TransportInstruction(protocolVersion: 2, newNum: 1, ackNum: $0.newNum, diff: payload) }

        let received = OutputLog()
        let done = expectation(description: "all output")
        let runtime = try await startRuntime(sockets: [MockMoshDatagramSocket(server: server)], onOutput: { data in
            if received.append(data) == chunks.count { done.fulfill() }
        })
        await fulfillment(of: [done], timeout: 5)
        await runtime.stop()

        XCTAssertEqual(received.chunks, chunks)
    }

    private static let key = "AAAAAAAAAAAAAAAAAAAAAA"

    private func makeServer() throws -> MockMoshServer {
        try MockMoshServer(sessionKey: SessionKey.decode(Self.key))
    }

    private func startRuntime(
        sockets: [MockMoshDatagramSocket],
        onOutput: (@Sendable (Data) -> Void)? = nil,
        onEvent: (@Sendable (MoshRuntime.Event) -> Void)? = nil
    ) async throws -> MoshRuntime {
        let pending = SocketQueue(sockets)
        var config = MoshRuntime.Configuration()
        config.socketFactory = { _, _ in pending.next() }
        let runtime = MoshRuntime(configuration: config)
        await runtime.setHandlers(onOutput: onOutput, onRemoteResize: nil, onEvent: onEvent, onEchoAck: nil)
        try await start(runtime)
        return runtime
    }

    private func start(_ runtime: MoshRuntime) async throws {
        try await runtime.start(
            serverHost: "127.0.0.1",
            udpPort: 60000,
            key: Self.key,
            initialSize: TerminalSize(cols: 80, rows: 24)
        )
    }
}

private final class SocketQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [MockMoshDatagramSocket]

    init(_ sockets: [MockMoshDatagramSocket]) {
        self.sockets = sockets
    }

    func next() -> MockMoshDatagramSocket {
        lock.withLock { sockets.removeFirst() }
    }
}

private final class OutputLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Data] = []

    var chunks: [Data] {
        lock.withLock { stored }
    }

    func append(_ data: Data) -> Int {
        lock.withLock {
            stored.append(data)
            return stored.count
        }
    }
}

private final class MockMoshDatagramSocket: DatagramSocket, @unchecked Sendable {
    private let stateLock = NSLock()
    private var isClosed = false
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private let stream: AsyncThrowingStream<Data, Error>
    private var iterator: AsyncThrowingStream<Data, Error>.Iterator
    private let server: MockMoshServer
    private var pendingErrors: [Int32] = []
    private var nonces: [Data] = []

    var sentNonces: [Data] {
        stateLock.withLock { nonces }
    }

    func failNextSends(with errors: [Int32]) {
        stateLock.withLock { pendingErrors = errors }
    }

    init(server: MockMoshServer) {
        self.server = server
        var continuation: AsyncThrowingStream<Data, Error>.Continuation?
        let stream = AsyncThrowingStream<Data, Error> { continuation = $0 }
        self.stream = stream
        self.iterator = stream.makeAsyncIterator()
        self.continuation = continuation
    }

    func send(_ data: Data) throws {
        stateLock.lock()
        let closed = isClosed
        let error = pendingErrors.isEmpty ? nil : pendingErrors.removeFirst()
        nonces.append(data.prefix(8))
        stateLock.unlock()
        if closed {
            throw DatagramSocketError.closed
        }

        if let error {
            throw DatagramSocketError.sendFailed(errno: error)
        }

        let responses = server.handleInbound(data)
        for response in responses {
            continuation?.yield(response)
        }
    }

    func receive() async throws -> Data {
        guard let data = try await iterator.next() else {
            throw DatagramSocketError.closed
        }
        return data
    }

    func close() {
        stateLock.lock()
        if isClosed {
            stateLock.unlock()
            return
        }
        isClosed = true
        stateLock.unlock()
        continuation?.finish(throwing: DatagramSocketError.closed)
        continuation = nil
    }
}

private final class MockMoshServer: @unchecked Sendable {
    private let lock = NSLock()
    private var diffHandler: ((Data) -> Void)?
    private var replyHandler: ((TransportInstruction) -> TransportInstruction)?

    var onDiff: ((Data) -> Void)? {
        get { lock.withLock { diffHandler } }
        set { lock.withLock { diffHandler = newValue } }
    }

    var reply: ((TransportInstruction) -> TransportInstruction)? {
        get { lock.withLock { replyHandler } }
        set { lock.withLock { replyHandler = newValue } }
    }

    private let framing: MockServerFraming
    private let mtu: Int

    init(sessionKey: [UInt8], mtu: Int = 1400) throws {
        let ocbSession = try OCBSession(key16: sessionKey)
        let packetCodec = OCBPacketCodec(session: ocbSession)
        framing = MockServerFraming(packetCodec: packetCodec)
        self.mtu = mtu
    }

    func handleInbound(_ datagram: Data) -> [Data] {
        do {
            guard let instruction = try framing.processInboundDatagram(datagram) else {
                return []
            }
            if !instruction.diff.isEmpty {
                onDiff?(instruction.diff)
            }
            if let reply {
                return try framing.makeOutboundDatagrams(instruction: reply(instruction), mtu: mtu)
            }
            var response = TransportInstruction(protocolVersion: 2)
            if instruction.newNum != 0 {
                response.ackNum = instruction.newNum
            } else {
                response.ackNum = instruction.ackNum
            }
            return try framing.makeOutboundDatagrams(instruction: response, mtu: mtu)
        } catch {
            return []
        }
    }
}

private struct MockServerFraming {
    private let packetCodec: PacketCodec
    private let fragmentAssembly: FragmentAssembly
    private let sequenceCounter: SequenceCounter
    private let maxDecompressedBytes: Int
    private let packetOverheadBytes: Int

    init(
        packetCodec: PacketCodec,
        fragmentAssembly: FragmentAssembly = FragmentAssembly(),
        sequenceCounter: SequenceCounter = SequenceCounter(),
        maxDecompressedBytes: Int = ZlibCodec.defaultMaxOutputBytes,
        packetOverheadBytes: Int = TransportFraming.defaultPacketOverheadBytes
    ) {
        self.packetCodec = packetCodec
        self.fragmentAssembly = fragmentAssembly
        self.sequenceCounter = sequenceCounter
        self.maxDecompressedBytes = maxDecompressedBytes
        self.packetOverheadBytes = packetOverheadBytes
    }

    func makeOutboundDatagrams(instruction: TransportInstruction, mtu: Int) throws -> [Data] {
        try validateProtocolVersion(instruction.protocolVersion)

        let minimumDatagramMtu = packetOverheadBytes + Fragment.headerBytes + 1
        guard mtu >= minimumDatagramMtu else {
            throw TransportFramingError.mtuTooSmall(minimum: minimumDatagramMtu, actual: mtu)
        }

        let encoded = instruction.encode()
        let compressed = try ZlibCodec.compress(encoded)
        let fragmentBodyMtu = mtu - packetOverheadBytes - Fragment.headerBytes
        let fragmentId = sequenceCounter.next()
        let fragments = Fragmenter.makeFragments(instructionBytes: compressed, mtu: fragmentBodyMtu, id: fragmentId)

        return try fragments.map { fragment in
            let payload = fragment.encode()
            return try packetCodec.encode(payload: payload, direction: .toClient)
        }
    }

    func processInboundDatagram(_ datagram: Data) throws -> TransportInstruction? {
        let payload = try packetCodec.decode(datagram: datagram, expectedDirection: .toServer)
        let fragment = try Fragment(decode: payload)
        let isComplete = fragmentAssembly.add(fragment)
        guard isComplete else {
            return nil
        }

        let compressed = try fragmentAssembly.assembledBytes()
        let decompressed = try ZlibCodec.decompress(compressed, maxOutputBytes: maxDecompressedBytes)
        let instruction = try TransportInstruction(decode: decompressed)
        try validateProtocolVersion(instruction.protocolVersion)
        return instruction
    }

    private func validateProtocolVersion(_ actual: UInt32) throws {
        guard actual == TransportFraming.expectedProtocolVersion else {
            throw TransportFramingError.invalidProtocolVersion(
                expected: TransportFraming.expectedProtocolVersion,
                actual: actual
            )
        }
    }
}
