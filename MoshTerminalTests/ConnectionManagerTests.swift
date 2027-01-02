import Combine
import Network
import XCTest
@testable import MoshTerminal

@MainActor
final class ConnectionManagerTests: XCTestCase {
    func testConnectTransitionsToConnected() async {
        let host = makeHost()
        let bootstrapper = TestBootstrapper(results: [.success(makeBootstrapResult(connectInfo: makeConnectInfo()))])
        let engineFactory = TestEngineFactory(engines: [TestMoshEngine(behavior: .autoConnect)])
        let network = TestNetworkPathService(status: .satisfied)
        let manager = makeManager(bootstrapper: bootstrapper, engineFactory: engineFactory, network: network)

        manager.connect(
            host: host,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )

        await awaitState(manager) { state in
            if case .connected = state { return true }
            return false
        }

        XCTAssertEqual(bootstrapper.callCount, 1)
        XCTAssertEqual(engineFactory.createdEngines.first?.startCalls, 1)
        XCTAssertEqual(network.startMonitoringCallCount, 1)
    }

    func testConnectPublishesPersistenceOutcomeFromBootstrap() async {
        let host = makeHost()
        let bootstrapper = TestBootstrapper(results: [
            .success(
                makeBootstrapResult(
                    connectInfo: makeConnectInfo(),
                    outcome: .fallbackPlainShell(
                        reason: .tmuxInstallFailed(
                            installCommand: "sudo -n apt-get install -y tmux",
                            details: "sudo failed"
                        )
                    )
                )
            )
        ])
        let engineFactory = TestEngineFactory(engines: [TestMoshEngine(behavior: .autoConnect)])
        let manager = makeManager(bootstrapper: bootstrapper, engineFactory: engineFactory)

        manager.connect(
            host: host,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )

        await awaitHostState(manager, hostId: host.id) { state in
            if case .connected = state { return true }
            return false
        }

        XCTAssertEqual(
            manager.persistenceOutcome(for: host.id),
            .fallbackPlainShell(
                reason: .tmuxInstallFailed(
                    installCommand: "sudo -n apt-get install -y tmux",
                    details: "sudo failed"
                )
            )
        )
    }

    func testRetryPersistenceSetupTriggersFreshBootstrapAttempt() async {
        let host = makeHost()
        let bootstrapper = TestBootstrapper(results: [
            .success(
                makeBootstrapResult(
                    connectInfo: makeConnectInfo(port: 60001),
                    outcome: .fallbackPlainShell(
                        reason: .tmuxMissingConsentRequired(
                            installCommand: "sudo -n apt-get update && sudo -n apt-get install -y tmux"
                        )
                    )
                )
            ),
            .success(
                makeBootstrapResult(
                    connectInfo: makeConnectInfo(port: 60002),
                    outcome: .managedTmuxActive
                )
            )
        ])
        let engineFactory = TestEngineFactory(engines: [
            TestMoshEngine(behavior: .autoConnect),
            TestMoshEngine(behavior: .autoConnect)
        ])
        let hostRepository = TestHostRepository()
        hostRepository.stored = host
        let manager = makeManager(
            bootstrapper: bootstrapper,
            engineFactory: engineFactory,
            hostRepository: hostRepository
        )

        manager.connect(
            host: host,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )
        await awaitHostState(manager, hostId: host.id) { state in
            if case .connected = state { return true }
            return false
        }

        await manager.setTmuxSetupConsent(hostId: host.id, consent: .approved)
        manager.retryPersistenceSetup(hostId: host.id)

        await waitUntil(bootstrapper.callCount >= 2)
        await awaitHostState(manager, hostId: host.id) { state in
            if case .connected = state { return true }
            return false
        }

        XCTAssertEqual(manager.persistenceOutcome(for: host.id), .managedTmuxActive)
        XCTAssertEqual(hostRepository.upsertedHosts.last?.tmuxSetupConsent, .approved)
    }

    func testDisconnectWithResetManagedSessionForcesFreshManagedBootstrap() async {
        let host = makeHost()
        let bootstrapper = TestBootstrapper(results: [
            .success(makeBootstrapResult(connectInfo: makeConnectInfo(port: 60001), outcome: .managedTmuxActive)),
            .success(makeBootstrapResult(connectInfo: makeConnectInfo(port: 60002), outcome: .managedTmuxActive))
        ])
        let engineFactory = TestEngineFactory(engines: [
            TestMoshEngine(behavior: .autoConnect),
            TestMoshEngine(behavior: .autoConnect)
        ])
        let manager = makeManager(bootstrapper: bootstrapper, engineFactory: engineFactory)

        manager.connect(
            host: host,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )
        await awaitHostState(manager, hostId: host.id) { state in
            if case .connected = state { return true }
            return false
        }

        await manager.disconnect(hostId: host.id, clearSession: true, resetManagedSession: true)

        manager.connect(
            host: host,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )
        await waitUntil(bootstrapper.callCount >= 2)
        await awaitHostState(manager, hostId: host.id) { state in
            if case .connected = state { return true }
            return false
        }

        XCTAssertEqual(bootstrapper.resetManagedSessionFlags, [false, true])
    }

    func testReconnectIgnoresRepeatedTriggersWhileConnecting() async {
        let host = makeHost()
        let bootstrapper = TestBootstrapper(results: [])
        let engineFactory = TestEngineFactory(engines: [TestMoshEngine(behavior: .autoConnect)])
        let lifecycle = TestAppLifecycleService()
        let network = TestNetworkPathService(status: .satisfied)
        let manager = makeManager(
            bootstrapper: bootstrapper,
            engineFactory: engineFactory,
            lifecycle: lifecycle,
            network: network
        )

        manager.connect(
            host: host,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )

        await waitUntil(bootstrapper.isWaiting)
        lifecycle.send(.foreground)
        network.setStatus(.satisfied)
        lifecycle.send(.foreground)

        XCTAssertEqual(bootstrapper.callCount, 1)

        bootstrapper.resume(with: .success(makeBootstrapResult(connectInfo: makeConnectInfo())))
        await awaitState(manager) { state in
            if case .connected = state { return true }
            return false
        }
    }

    func testReconnectAttemptsResumeThenBootstrapsAfterTimeout() async {
        let host = makeHost()
        let connectInfoA = makeBootstrapResult(connectInfo: makeConnectInfo(port: 60001))
        let connectInfoB = makeBootstrapResult(connectInfo: makeConnectInfo(port: 60002))
        let bootstrapper = TestBootstrapper(results: [.success(connectInfoA), .success(connectInfoB)])
        let engines: [TestMoshEngine] = [
            TestMoshEngine(behavior: .autoConnect, resumes: false),
            TestMoshEngine(behavior: .autoConnect)
        ]
        let engineFactory = TestEngineFactory(engines: engines)
        let manager = makeManager(
            bootstrapper: bootstrapper,
            engineFactory: engineFactory,
            connectionTimeoutNanoseconds: 50_000_000
        )

        manager.connect(
            host: host,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )
        await awaitState(manager) { state in
            if case .connected = state { return true }
            return false
        }

        engines[0].emit(.disconnected)

        await waitUntil(bootstrapper.callCount >= 2)
        await awaitState(manager) { state in
            if case .connected = state { return true }
            return false
        }

        XCTAssertEqual(bootstrapper.callCount, 2)
        XCTAssertEqual(engineFactory.createdEngines.count, 2)
        XCTAssertEqual(engines[0].startCalls, 2)
        XCTAssertNil(manager.failure)
    }

    func testDisconnectDoesNotTriggerReconnectOrFailure() async {
        let host = makeHost()
        let bootstrapper = TestBootstrapper(results: [.success(makeBootstrapResult(connectInfo: makeConnectInfo()))])
        let engines = [
            TestMoshEngine(behavior: .autoConnect, stopState: .disconnected),
            TestMoshEngine(behavior: .autoConnect, stopState: .disconnected)
        ]
        let engineFactory = TestEngineFactory(engines: engines)
        let lifecycle = TestAppLifecycleService()
        let network = TestNetworkPathService(status: .satisfied)
        let manager = makeManager(
            bootstrapper: bootstrapper,
            engineFactory: engineFactory,
            lifecycle: lifecycle,
            network: network
        )

        manager.connect(
            host: host,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )

        await awaitState(manager) { state in
            if case .connected = state { return true }
            return false
        }

        await manager.disconnect(clearSession: false)
        lifecycle.send(.foreground)
        network.setStatus(.satisfied)
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(manager.state, .idle)
        XCTAssertNil(manager.failure)
        XCTAssertEqual(engineFactory.createdEngines.count, 1)
        XCTAssertEqual(bootstrapper.callCount, 1)
    }

    func testForegroundReconnectSkipsHostsThatWereNeverConnected() async {
        let hostA = makeHost(name: "A", hostname: "a.example.com", keyRefId: "key-a")
        let hostB = makeHost(name: "B", hostname: "b.example.com", keyRefId: "key-b")
        let bootstrapper = TestBootstrapper(results: [.success(makeBootstrapResult(connectInfo: makeConnectInfo()))])
        let engineFactory = TestEngineFactory(engines: [
            TestMoshEngine(behavior: .autoConnect),
            TestMoshEngine(behavior: .autoConnect)
        ])
        let lifecycle = TestAppLifecycleService()
        let network = TestNetworkPathService(status: .satisfied)
        let manager = makeManager(
            bootstrapper: bootstrapper,
            engineFactory: engineFactory,
            lifecycle: lifecycle,
            network: network
        )

        _ = manager.controller(for: hostB)

        manager.connect(
            host: hostA,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )
        await awaitHostState(manager, hostId: hostA.id) { state in
            if case .connected = state { return true }
            return false
        }

        lifecycle.send(.background)
        await awaitHostState(manager, hostId: hostA.id) { state in
            if case .disconnected = state { return true }
            return false
        }

        lifecycle.send(.foreground)
        await awaitHostState(manager, hostId: hostA.id) { state in
            if case .connected = state { return true }
            return false
        }
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(bootstrapper.callCount, 1)
        XCTAssertEqual(engineFactory.createdEngines.count, 1)
        XCTAssertEqual(manager.state(for: hostB.id), .idle)
        XCTAssertNil(manager.failure(for: hostB.id))
    }

    func testBackgroundMarksDisconnectedWithoutFailureAndReconnectsOnForeground() async {
        let host = makeHost()
        let bootstrapper = TestBootstrapper(results: [.success(makeBootstrapResult(connectInfo: makeConnectInfo()))])
        let engines = [
            TestMoshEngine(behavior: .autoConnect),
            TestMoshEngine(behavior: .autoConnect)
        ]
        let engineFactory = TestEngineFactory(engines: engines)
        let lifecycle = TestAppLifecycleService()
        let network = TestNetworkPathService(status: .satisfied)
        let manager = makeManager(
            bootstrapper: bootstrapper,
            engineFactory: engineFactory,
            lifecycle: lifecycle,
            network: network
        )

        manager.connect(
            host: host,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )

        await awaitState(manager) { state in
            if case .connected = state { return true }
            return false
        }

        lifecycle.send(.background)

        await awaitState(manager) { state in
            if case .disconnected = state { return true }
            return false
        }

        XCTAssertNil(manager.failure)

        lifecycle.send(.foreground)

        await awaitState(manager) { state in
            if case .connected = state { return true }
            return false
        }

        // The same engine resumes, because it owns the session's transport state.
        XCTAssertEqual(engineFactory.createdEngines.count, 1)
        XCTAssertEqual(engines[0].startCalls, 2)
        XCTAssertEqual(bootstrapper.callCount, 1)
    }

    func testDroppedSessionReconnectsWhenTheNetworkReturns() async {
        let host = makeHost()
        let bootstrapper = TestBootstrapper(results: [.success(makeBootstrapResult(connectInfo: makeConnectInfo()))])
        let engine = TestMoshEngine(behavior: .autoConnect)
        let network = TestNetworkPathService(status: .satisfied)
        let manager = makeManager(
            bootstrapper: bootstrapper,
            engineFactory: TestEngineFactory(engines: [engine]),
            network: network
        )
        manager.connect(host: host, controller: TerminalSessionController(), hostKeyPrompter: SSHHostKeyPrompt { _ in true })
        await awaitState(manager) { $0 == .connected }

        network.setStatus(.unsatisfied)
        engine.emit(.failed(.udpUnreachable))
        await awaitState(manager) { if case .failed = $0 { return true } else { return false } }
        XCTAssertEqual(engine.startCalls, 1)

        network.setStatus(.satisfied)
        await awaitState(manager, matches: { $0 == .connected }, timeout: 5)
        XCTAssertEqual(engine.startCalls, 2)
    }

    func testLeavingTheAppMidConnectRestartsTheAttemptOnReturn() async {
        let host = makeHost()
        let bootstrapper = TestBootstrapper(results: [])
        let lifecycle = TestAppLifecycleService()
        let manager = makeManager(
            bootstrapper: bootstrapper,
            engineFactory: TestEngineFactory(engines: [TestMoshEngine(behavior: .autoConnect)]),
            lifecycle: lifecycle
        )
        manager.connect(host: host, controller: TerminalSessionController(), hostKeyPrompter: SSHHostKeyPrompt { _ in true })
        await waitUntil(bootstrapper.isWaiting)

        lifecycle.send(.background)
        await awaitState(manager) { $0 == .disconnected }
        bootstrapper.resume(with: .failure(SSHClientError.cancelled))
        bootstrapper.results = [.success(makeBootstrapResult(connectInfo: makeConnectInfo()))]
        lifecycle.send(.foreground)

        await awaitState(manager, matches: { $0 == .connected }, timeout: 5)
    }

    func testReturningBeforeBackgroundCleanupFinishesStillReconnects() async {
        let host = makeHost()
        let bootstrapper = TestBootstrapper(results: [.success(makeBootstrapResult(connectInfo: makeConnectInfo()))])
        let engine = TestMoshEngine(behavior: .autoConnect)
        engine.stopDelayNanoseconds = 100_000_000
        let lifecycle = TestAppLifecycleService()
        let manager = makeManager(
            bootstrapper: bootstrapper,
            engineFactory: TestEngineFactory(engines: [engine]),
            lifecycle: lifecycle
        )
        manager.connect(host: host, controller: TerminalSessionController(), hostKeyPrompter: SSHHostKeyPrompt { _ in true })
        await awaitState(manager) { $0 == .connected }

        lifecycle.send(.background)
        await waitUntil(engine.stopCalls == 1)
        lifecycle.send(.foreground)

        await waitUntil(engine.startCalls == 2, timeout: 5)
        await awaitState(manager) { $0 == .connected }
    }

    func testOutputReceivedWhileTheEngineStopsIsNotLost() async {
        let engine = TestMoshEngine(behavior: .autoConnect)
        let lifecycle = TestAppLifecycleService()
        let manager = makeManager(
            bootstrapper: TestBootstrapper(results: [.success(makeBootstrapResult(connectInfo: makeConnectInfo()))]),
            engineFactory: TestEngineFactory(engines: [engine]),
            lifecycle: lifecycle
        )
        let controller = TerminalSessionController()
        manager.connect(host: makeHost(), controller: controller, hostKeyPrompter: SSHHostKeyPrompt { _ in true })
        await awaitState(manager) { $0 == .connected }

        // The transport has already acked this output, so the server won't send it again after a resume.
        engine.stopDelayNanoseconds = 50_000_000
        lifecycle.send(.background)
        await waitUntil(engine.stopCalls == 1)
        engine.onOutput?(Data("\u{1B}[?2004h".utf8))
        await awaitState(manager) { $0 == .disconnected }
        lifecycle.send(.foreground)
        await awaitState(manager) { $0 == .connected }

        XCTAssertTrue(controller.isBracketedPasteEnabled)
    }

    func testSessionsThatEndAtOnceReconnectMoreAndMoreSlowly() async {
        let engine = TestMoshEngine(behavior: .autoConnect)
        let delays = DelayLog()
        let manager = makeManager(
            bootstrapper: TestBootstrapper(results: [.success(makeBootstrapResult(connectInfo: makeConnectInfo()))]),
            engineFactory: TestEngineFactory(engines: [engine]),
            sleep: { delays.append($0) }
        )
        manager.connect(host: makeHost(), controller: TerminalSessionController(), hostKeyPrompter: SSHHostKeyPrompt { _ in true })
        for attempt in 1...4 {
            await waitUntil(engine.startCalls == attempt && manager.state == .connected )
            try? await Task.sleep(nanoseconds: 20_000_000)
            engine.emit(.disconnected)
        }
        await waitUntil(engine.startCalls == 5)

        XCTAssertEqual(delays.values.count, 4)
        XCTAssertGreaterThan(delays.values.last ?? 0, 2_000_000_000)
    }

    func testKeystrokesReachTheEngineInOrder() async {
        let engine = TestMoshEngine(behavior: .autoConnect)
        let manager = makeManager(
            bootstrapper: TestBootstrapper(results: [.success(makeBootstrapResult(connectInfo: makeConnectInfo()))]),
            engineFactory: TestEngineFactory(engines: [engine])
        )
        let controller = TerminalSessionController()
        manager.connect(host: makeHost(), controller: controller, hostKeyPrompter: SSHHostKeyPrompt { _ in true })
        await awaitState(manager) { $0 == .connected }

        engine.firstInputDelayNanoseconds = 50_000_000
        let keys = (0..<20).map { Data([UInt8($0)]) }
        keys.forEach { controller.onInput?($0) }

        await waitUntil(engine.inputs.count == keys.count, timeout: 5)
        XCTAssertEqual(engine.inputs, keys)
    }

    func testReconnectKeepsEditsMadeInTheHostList() async {
        let host = makeHost()
        let hostRepository = TestHostRepository()
        let manager = makeManager(
            bootstrapper: TestBootstrapper(results: [.success(makeBootstrapResult(connectInfo: makeConnectInfo()))]),
            engineFactory: TestEngineFactory(engines: [TestMoshEngine(behavior: .autoConnect)]),
            hostRepository: hostRepository
        )
        // The session below still holds `host` as it was before this edit.
        var edited = host
        edited.hostname = "new.example.com"
        hostRepository.stored = edited

        manager.connect(host: host, controller: TerminalSessionController(), hostKeyPrompter: SSHHostKeyPrompt { _ in true })
        await waitUntil(!hostRepository.upsertedHosts.isEmpty)

        XCTAssertEqual(hostRepository.upsertedHosts.last?.hostname, "new.example.com")
        XCTAssertNotNil(hostRepository.upsertedHosts.last?.lastConnectedAt)
    }

    func testConnectUpdatesLastConnectedAt() async {
        let host = makeHost()
        let bootstrapper = TestBootstrapper(results: [.success(makeBootstrapResult(connectInfo: makeConnectInfo()))])
        let engineFactory = TestEngineFactory(engines: [TestMoshEngine(behavior: .autoConnect)])
        let hostRepository = TestHostRepository()
        hostRepository.stored = host
        let manager = makeManager(
            bootstrapper: bootstrapper,
            engineFactory: engineFactory,
            hostRepository: hostRepository
        )

        manager.connect(
            host: host,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )

        await awaitState(manager) { state in
            if case .connected = state { return true }
            return false
        }

        await waitUntil(!hostRepository.upsertedHosts.isEmpty)

        let updatedHost = hostRepository.upsertedHosts.last
        XCTAssertEqual(updatedHost?.id, host.id)
        XCTAssertNotNil(updatedHost?.lastConnectedAt)
    }

    func testControllerForHostReusesActiveController() async {
        let host = makeHost()
        let bootstrapper = TestBootstrapper(results: [.success(makeBootstrapResult(connectInfo: makeConnectInfo()))])
        let engineFactory = TestEngineFactory(engines: [TestMoshEngine(behavior: .autoConnect)])
        let manager = makeManager(bootstrapper: bootstrapper, engineFactory: engineFactory)
        let controller = manager.controller(for: host)

        manager.connect(
            host: host,
            controller: controller,
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )

        await awaitState(manager) { state in
            if case .connected = state { return true }
            return false
        }

        let reused = manager.controller(for: host)
        XCTAssertTrue(reused === controller)
    }

    func testControllerForHostResetsAfterClearSessionDisconnect() async {
        let host = makeHost()
        let bootstrapper = TestBootstrapper(results: [.success(makeBootstrapResult(connectInfo: makeConnectInfo()))])
        let engineFactory = TestEngineFactory(engines: [TestMoshEngine(behavior: .autoConnect)])
        let manager = makeManager(bootstrapper: bootstrapper, engineFactory: engineFactory)
        let controller = manager.controller(for: host)

        manager.connect(
            host: host,
            controller: controller,
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )

        await awaitState(manager) { state in
            if case .connected = state { return true }
            return false
        }

        await manager.disconnect(clearSession: true)

        let refreshed = manager.controller(for: host)
        XCTAssertFalse(refreshed === controller)
    }

    func testMultipleHostsCanConnectConcurrentlyWithoutStateBleed() async {
        let hostA = makeHost(name: "A", hostname: "a.example.com", keyRefId: "key-a")
        let hostB = makeHost(name: "B", hostname: "b.example.com", keyRefId: "key-b")
        let bootstrapper = TestBootstrapper(results: [
            .success(makeBootstrapResult(connectInfo: makeConnectInfo(port: 61001))),
            .success(makeBootstrapResult(connectInfo: makeConnectInfo(port: 61002)))
        ])
        let engineFactory = TestEngineFactory(engines: [
            TestMoshEngine(behavior: .autoConnect),
            TestMoshEngine(behavior: .autoConnect)
        ])
        let manager = makeManager(bootstrapper: bootstrapper, engineFactory: engineFactory)

        manager.connect(
            host: hostA,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )
        await awaitHostState(manager, hostId: hostA.id) { state in
            if case .connected = state { return true }
            return false
        }

        manager.connect(
            host: hostB,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )
        await awaitHostState(manager, hostId: hostB.id) { state in
            if case .connected = state { return true }
            return false
        }

        XCTAssertEqual(manager.state(for: hostA.id), .connected)
        XCTAssertEqual(manager.state(for: hostB.id), .connected)
        XCTAssertEqual(bootstrapper.callCount, 2)
        XCTAssertEqual(engineFactory.createdEngines.count, 2)
    }

    func testDisconnectingOneHostDoesNotImpactOtherHostSession() async {
        let hostA = makeHost(name: "A", hostname: "a.example.com", keyRefId: "key-a")
        let hostB = makeHost(name: "B", hostname: "b.example.com", keyRefId: "key-b")
        let bootstrapper = TestBootstrapper(results: [
            .success(makeBootstrapResult(connectInfo: makeConnectInfo(port: 62001))),
            .success(makeBootstrapResult(connectInfo: makeConnectInfo(port: 62002)))
        ])
        let engineFactory = TestEngineFactory(engines: [
            TestMoshEngine(behavior: .autoConnect),
            TestMoshEngine(behavior: .autoConnect)
        ])
        let manager = makeManager(bootstrapper: bootstrapper, engineFactory: engineFactory)

        manager.connect(
            host: hostA,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )
        await awaitHostState(manager, hostId: hostA.id) { state in
            if case .connected = state { return true }
            return false
        }

        manager.connect(
            host: hostB,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )
        await awaitHostState(manager, hostId: hostB.id) { state in
            if case .connected = state { return true }
            return false
        }

        await manager.disconnect(hostId: hostB.id, clearSession: true)

        XCTAssertEqual(manager.state(for: hostA.id), .connected)
        XCTAssertEqual(manager.state(for: hostB.id), .idle)
        XCTAssertNil(manager.failure(for: hostA.id))
        XCTAssertNil(manager.failure(for: hostB.id))
    }

    func testFailureIsScopedToFailingHostOnly() async {
        let hostA = makeHost(name: "A", hostname: "a.example.com", keyRefId: "key-a")
        let hostB = makeHost(name: "B", hostname: "b.example.com", keyRefId: "key-b")
        let bootstrapper = TestBootstrapper(results: [
            .success(makeBootstrapResult(connectInfo: makeConnectInfo(port: 63001))),
            .success(makeBootstrapResult(connectInfo: makeConnectInfo(port: 63002)))
        ])
        let engineFactory = TestEngineFactory(engines: [
            TestMoshEngine(behavior: .autoConnect),
            TestMoshEngine(behavior: .failStart)
        ])
        let manager = makeManager(bootstrapper: bootstrapper, engineFactory: engineFactory)

        manager.connect(
            host: hostA,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )
        await awaitHostState(manager, hostId: hostA.id) { state in
            if case .connected = state { return true }
            return false
        }

        manager.connect(
            host: hostB,
            controller: TerminalSessionController(),
            hostKeyPrompter: SSHHostKeyPrompt { _ in true }
        )
        await awaitHostState(manager, hostId: hostB.id) { state in
            if case .failed = state { return true }
            return false
        }

        XCTAssertEqual(manager.state(for: hostA.id), .connected)
        XCTAssertNil(manager.failure(for: hostA.id))
        XCTAssertNotNil(manager.failure(for: hostB.id))
    }

    private func makeManager(
        bootstrapper: TestBootstrapper,
        engineFactory: TestEngineFactory,
        lifecycle: TestAppLifecycleService = TestAppLifecycleService(),
        network: TestNetworkPathService = TestNetworkPathService(status: .satisfied),
        connectionTimeoutNanoseconds: UInt64 = 200_000_000,
        hostRepository: TestHostRepository = TestHostRepository(),
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) -> ConnectionManager {
        ConnectionManager(
            keyStore: TestKeyStore(),
            hostRepository: hostRepository,
            moshBootstrapper: bootstrapper,
            moshEngineFactory: { engineFactory.make() },
            appLifecycleService: lifecycle,
            networkPathService: network,
            connectionTimeoutNanoseconds: connectionTimeoutNanoseconds,
            sleep: sleep
        )
    }

    private func makeHost() -> HostProfile {
        makeHost(name: "Test", hostname: "example.com", keyRefId: "key-1")
    }

    private func makeHost(name: String, hostname: String, keyRefId: String) -> HostProfile {
        HostProfile(
            displayName: name,
            hostname: hostname,
            username: "mosh",
            sshPort: 22,
            keyRefId: keyRefId,
            lastConnectedAt: nil
        )
    }

    private func makeConnectInfo(port: Int = 60000) -> MoshConnectInfo {
        MoshConnectInfo(udpPort: port, sessionKey: "abc123=", serverAddress: "example.com")
    }

    private func makeBootstrapResult(
        connectInfo: MoshConnectInfo,
        outcome: PersistenceOutcome = .managedTmuxActive
    ) -> MoshBootstrapResult {
        MoshBootstrapResult(connectInfo: connectInfo, persistenceOutcome: outcome)
    }

    private func awaitState(
        _ manager: ConnectionManager,
        matches: @escaping (ConnectionManager.State) -> Bool,
        timeout: TimeInterval = 1.5
    ) async {
        if matches(manager.state) { return }
        let expectation = expectation(description: "state change")
        expectation.assertForOverFulfill = false
        var cancellable: AnyCancellable?
        cancellable = manager.$state.sink { state in
            if matches(state) {
                expectation.fulfill()
            }
        }
        await fulfillment(of: [expectation], timeout: timeout)
        cancellable?.cancel()
    }

    private func awaitHostState(
        _ manager: ConnectionManager,
        hostId: UUID,
        matches: @escaping (ConnectionManager.State) -> Bool,
        timeout: TimeInterval = 1.5
    ) async {
        if matches(manager.state(for: hostId)) { return }
        let expectation = expectation(description: "host state change")
        expectation.assertForOverFulfill = false
        var cancellable: AnyCancellable?
        cancellable = manager.$statesByHostId.sink { states in
            let hostState = states[hostId] ?? .idle
            if matches(hostState) {
                expectation.fulfill()
            }
        }
        await fulfillment(of: [expectation], timeout: timeout)
        cancellable?.cancel()
    }

    private func waitUntil(
        _ condition: @autoclosure @escaping () -> Bool,
        timeout: TimeInterval = 1.5
    ) async {
        let start = Date()
        while !condition() && Date().timeIntervalSince(start) < timeout {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition())
    }
}

private final class DelayLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [UInt64] = []

    var values: [UInt64] {
        lock.withLock { stored }
    }

    func append(_ value: UInt64) {
        lock.withLock { stored.append(value) }
    }
}

private final class TestAppLifecycleService: AppLifecycleProviding {
    var state: AppLifecycleService.State = .foreground
    private let subject = PassthroughSubject<AppLifecycleService.Event, Never>()

    var eventsPublisher: AnyPublisher<AppLifecycleService.Event, Never> {
        subject.eraseToAnyPublisher()
    }

    func send(_ event: AppLifecycleService.Event) {
        switch event {
        case .foreground:
            state = .foreground
        case .background:
            state = .background
        }
        subject.send(event)
    }
}

private final class TestNetworkPathService: NetworkPathProviding {
    @Published private var pathInfo: NetworkPathService.PathInfo
    private(set) var startMonitoringCallCount = 0

    init(status: NWPath.Status) {
        self.pathInfo = NetworkPathService.PathInfo(status: status, interfaceType: .wifi)
    }

    var pathInfoPublisher: AnyPublisher<NetworkPathService.PathInfo, Never> {
        $pathInfo.eraseToAnyPublisher()
    }

    var isSatisfied: Bool {
        pathInfo.status == .satisfied
    }

    func setStatus(_ status: NWPath.Status) {
        pathInfo = NetworkPathService.PathInfo(status: status, interfaceType: pathInfo.interfaceType)
    }

    func startMonitoring() {
        startMonitoringCallCount += 1
    }
}

private struct TestKeyStore: PrivateKeyStoring {
    func loadPrivateKeyData(keyRefId: String) throws -> Data {
        Data("key".utf8)
    }

    func metadata(keyRefId: String) throws -> StoredPrivateKeyMetadata? {
        StoredPrivateKeyMetadata(
            id: keyRefId,
            label: "Test Key",
            keyType: .rsa,
            requiresPassphrase: false,
            addedAt: Date()
        )
    }
}

private final class TestHostRepository: HostPersisting {
    private(set) var upsertedHosts: [HostProfile] = []
    var stored: HostProfile?

    func update(id: UUID, _ change: @escaping @Sendable (inout HostProfile) -> Void) async throws {
        guard var host = stored, host.id == id else { return }
        change(&host)
        stored = host
        upsertedHosts.append(host)
    }

    func upsert(_ host: HostProfile) async throws {
        upsertedHosts.append(host)
    }
}

private final class TestBootstrapper: MoshBootstrapping {
    var results: [Result<MoshBootstrapResult, Error>]
    private(set) var callCount = 0
    private(set) var resetManagedSessionFlags: [Bool] = []
    private var continuation: CheckedContinuation<MoshBootstrapResult, Error>?

    init(results: [Result<MoshBootstrapResult, Error>]) {
        self.results = results
    }

    var isWaiting: Bool {
        continuation != nil
    }

    func resume(with result: Result<MoshBootstrapResult, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }

    func bootstrap(
        host: HostProfile,
        privateKey: Data,
        passphrase: String?,
        hostKeyPrompter: SSHHostKeyPrompting,
        resetManagedSession: Bool
    ) async throws -> MoshBootstrapResult {
        _ = host
        _ = privateKey
        _ = passphrase
        _ = hostKeyPrompter
        callCount += 1
        resetManagedSessionFlags.append(resetManagedSession)
        if !results.isEmpty {
            return try results.removeFirst().get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }
}

private final class TestEngineFactory: @unchecked Sendable {
    private(set) var createdEngines: [TestMoshEngine] = []
    private var engines: [TestMoshEngine]

    init(engines: [TestMoshEngine]) {
        self.engines = engines
    }

    func make() -> MoshEngine {
        let engine = engines.removeFirst()
        createdEngines.append(engine)
        return engine
    }
}

private final class TestMoshEngine: MoshEngine, @unchecked Sendable {
    enum Behavior {
        case autoConnect
        case neverConnect
        case failStart
    }

    var onOutput: (@Sendable (Data) -> Void)?
    var onRemoteResize: (@Sendable (TerminalSize) -> Void)?
    var onStateChange: (@Sendable (MoshEngineState) -> Void)?

    let behavior: Behavior
    let stopState: MoshEngineState
    private let resumes: Bool
    private(set) var startCalls = 0
    private(set) var stopCalls = 0
    private let lock = NSLock()
    private var recordedInputs: [Data] = []
    private var inputCalls = 0
    var firstInputDelayNanoseconds: UInt64 = 0
    var stopDelayNanoseconds: UInt64 = 0

    var inputs: [Data] {
        lock.withLock { recordedInputs }
    }

    init(behavior: Behavior, stopState: MoshEngineState = .idle, resumes: Bool = true) {
        self.resumes = resumes
        self.behavior = behavior
        self.stopState = stopState
    }

    func start(connectInfo: MoshConnectInfo, initialTerminalSize: TerminalSize) async throws {
        startCalls += 1
        emit(.starting)
        if startCalls > 1, !resumes { return }
        switch behavior {
        case .autoConnect:
            emit(.connected)
        case .neverConnect:
            break
        case .failStart:
            throw MoshEngineError.startFailed(message: "fail")
        }
    }

    func sendInput(_ bytes: Data) async {
        let isFirst = lock.withLock {
            inputCalls += 1
            return inputCalls == 1
        }
        if isFirst, firstInputDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: firstInputDelayNanoseconds)
        }
        lock.withLock { recordedInputs.append(bytes) }
    }
    func updateTerminalSize(cols: Int, rows: Int) async {}

    func stop() async {
        stopCalls += 1
        if stopDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: stopDelayNanoseconds)
        }
        emit(stopState)
    }

    func emit(_ state: MoshEngineState) {
        onStateChange?(state)
    }
}
