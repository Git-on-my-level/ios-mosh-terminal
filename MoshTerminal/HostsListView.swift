import SwiftUI

@MainActor
final class HostsListViewModel: ObservableObject {
    @Published var hosts: [HostProfile] = []
    @Published var alertMessage: String?

    private let hostRepository: any HostRepositoryProtocol

    init(hostRepository: any HostRepositoryProtocol) {
        self.hostRepository = hostRepository
    }

    func loadHosts() async {
        StartupDiagnostics.shared.markHostsLoadStart()
        do {
            let loaded = try await hostRepository.all()
            hosts = loaded.sorted(by: HostsListViewModel.sortHosts)
            StartupDiagnostics.shared.markHostsLoadEnd()
        } catch {
            alertMessage = error.localizedDescription
            StartupDiagnostics.shared.markHostsLoadEnd()
        }
    }

    func deleteHosts(at offsets: IndexSet) async {
        let ids = offsets.map { hosts[$0].id }
        for id in ids {
            await deleteHost(id: id)
        }
        await loadHosts()
    }

    func deleteHost(id: UUID) async {
        do {
            try await hostRepository.delete(id: id)
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    private static func sortHosts(lhs: HostProfile, rhs: HostProfile) -> Bool {
        let lhsName = lhs.resolvedDisplayName.lowercased()
        let rhsName = rhs.resolvedDisplayName.lowercased()
        if lhsName != rhsName {
            return lhsName < rhsName
        }
        if lhs.hostname != rhs.hostname {
            return lhs.hostname < rhs.hostname
        }
        return lhs.username < rhs.username
    }
}

struct HostsListView: View {
    @StateObject private var viewModel: HostsListViewModel
    @SceneStorage("hosts.selectedHostID") private var selectedHostID: String?
    @State private var compactColumn: NavigationSplitViewColumn = .sidebar
    @State private var editorContext: HostEditorContext?
    @State private var pendingHostDeletion: [HostProfile] = []
    @State private var isShowingDeleteConfirmation = false

    private let hostRepository: any HostRepositoryProtocol
    private let keyStore: any PrivateKeyManaging
    @ObservedObject private var connectionManager: ConnectionManager

    init(
        hostRepository: any HostRepositoryProtocol,
        keyStore: any PrivateKeyManaging,
        connectionManager: ConnectionManager
    ) {
        self.hostRepository = hostRepository
        self.keyStore = keyStore
        _connectionManager = ObservedObject(wrappedValue: connectionManager)
        _viewModel = StateObject(wrappedValue: HostsListViewModel(hostRepository: hostRepository))
    }

    private var selectedHost: HostProfile? {
        guard let id = selection.wrappedValue else { return nil }
        return viewModel.hosts.first { $0.id == id }
    }

    private var selection: Binding<UUID?> {
        Binding(
            get: { selectedHostID.flatMap(UUID.init(uuidString:)) },
            set: { selectedHostID = $0?.uuidString }
        )
    }

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $compactColumn) {
            hostList
        } detail: {
            if let host = selectedHost {
                TerminalView(
                    host: host,
                    dependencies: TerminalSessionDependencies(connectionManager: connectionManager),
                    onBack: {
                        selectedHostID = nil
                        compactColumn = .sidebar
                    }
                )
                .id(host.id)
            } else {
                ContentUnavailableView("Select a Host", systemImage: "terminal")
            }
        }
        .navigationSplitViewStyle(.balanced)
        .task {
            await viewModel.loadHosts()
            if selectedHost != nil {
                compactColumn = .detail
            } else if viewModel.alertMessage == nil {
                selectedHostID = nil
            }
        }
    }

    @ViewBuilder
    private var hostList: some View {
        let metrics = AppTheme.metrics
        List(selection: selection) {
            if viewModel.hosts.isEmpty {
                EmptyStateActionView(
                    title: "No Hosts",
                    systemImage: "server.rack",
                    description: "Add a host to get started.",
                    actionTitle: "Add Host",
                    action: { editorContext = HostEditorContext(mode: .create) }
                )
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                ForEach(viewModel.hosts) { host in
                    let state = connectionManager.state(for: host.id)
                    NavigationLink(value: host.id) {
                        CardRow(isActive: state.isActive) {
                            HostRowView(
                                host: host,
                                connectionState: state,
                                persistenceOutcome: connectionManager.persistenceOutcome(for: host.id)
                            )
                        }
                        .accessibilityIdentifier("host.row.\(host.id.uuidString)")
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: metrics.rowSpacing / 2, leading: 16, bottom: metrics.rowSpacing / 2, trailing: 16))
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("Delete", role: .destructive) {
                            requestDelete(host)
                        }
                        Button("Edit") {
                            editorContext = HostEditorContext(mode: .edit(host))
                        }
                        .tint(.blue)
                    }
                    .contextMenu {
                        Button {
                            editorContext = HostEditorContext(mode: .edit(host))
                        } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                        Divider()
                        Button(role: .destructive) {
                            requestDelete(host)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
                .onDelete { offsets in
                    requestDelete(at: offsets)
                }
            }
        }
        .listStyle(.plain)
        .listSectionSpacing(metrics.rowSpacing)
        .navigationTitle("Hosts")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    editorContext = HostEditorContext(mode: .create)
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add Host")
            }
        }
        .sheet(item: $editorContext) { context in
            NavigationStack {
                HostEditorView(
                    host: context.host,
                    hostRepository: hostRepository,
                    keyStore: keyStore
                ) { _ in
                    Task { await viewModel.loadHosts() }
                }
            }
        }
        .alert(deleteAlertTitle, isPresented: $isShowingDeleteConfirmation) {
            Button("Cancel", role: .cancel) {
                pendingHostDeletion = []
            }
            Button(deleteConfirmationButtonTitle, role: .destructive) {
                Task { await confirmHostDeletion() }
            }
        } message: {
            Text(deleteAlertMessage)
        }
        .alert(
            "Hosts",
            isPresented: Binding(get: { viewModel.alertMessage != nil }, set: { _ in viewModel.alertMessage = nil })
        ) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(viewModel.alertMessage ?? "")
        }
        .appScreenBackground()
    }

    private var deleteAlertTitle: String {
        pendingHostDeletion.count == 1 ? "Delete Host?" : "Delete Hosts?"
    }

    private var deleteConfirmationButtonTitle: String {
        pendingHostDeletion.count == 1 ? "Delete Host" : "Delete \(pendingHostDeletion.count) Hosts"
    }

    private var deleteAlertMessage: String {
        guard pendingHostDeletion.count == 1, let host = pendingHostDeletion.first else {
            return "This will permanently remove the selected hosts."
        }
        return "Delete \"\(host.resolvedDisplayName)\"? This cannot be undone."
    }

    private func requestDelete(_ host: HostProfile) {
        pendingHostDeletion = [host]
        isShowingDeleteConfirmation = true
    }

    private func requestDelete(at offsets: IndexSet) {
        let hosts = offsets.map { viewModel.hosts[$0] }
        guard !hosts.isEmpty else {
            return
        }
        pendingHostDeletion = hosts
        isShowingDeleteConfirmation = true
    }

    private func confirmHostDeletion() async {
        let hostsToDelete = pendingHostDeletion
        pendingHostDeletion = []
        guard !hostsToDelete.isEmpty else {
            return
        }
        await deleteHosts(hostsToDelete)
    }

    private func deleteHosts(_ hosts: [HostProfile]) async {
        for host in hosts {
            if selectedHost?.id == host.id {
                selectedHostID = nil
                compactColumn = .sidebar
            }
            await connectionManager.disconnect(hostId: host.id, clearSession: true)
            await viewModel.deleteHost(id: host.id)
        }
        await viewModel.loadHosts()
    }
}

private struct HostRowView: View {
    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    let host: HostProfile
    let connectionState: ConnectionManager.State
    let persistenceOutcome: PersistenceOutcome?
    @Environment(\.colorScheme) private var colorScheme

    private var lastConnectedText: String? {
        guard let date = host.lastConnectedAt else {
            return nil
        }
        let relative = Self.relativeDateFormatter.localizedString(for: date, relativeTo: Date())
        return "Last connected \(relative)"
    }

    var body: some View {
        let colors = AppTheme.colors(for: colorScheme)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(host.resolvedDisplayName)
                    .font(AppTheme.typography.headline)
                    .foregroundStyle(colors.primaryText)
                Spacer(minLength: 8)
                StatusBadge(state: badgeState)
            }
            Text("\(host.username)@\(host.hostname)")
                .font(AppTheme.typography.captionMonospaced)
                .foregroundStyle(colors.secondaryText)
            if let lastConnectedText {
                Text(lastConnectedText)
                    .font(AppTheme.typography.caption)
                    .foregroundStyle(colors.secondaryText)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: badgeState)
    }

    private var badgeState: HostStatusBadgeState {
        switch connectionState {
        case .bootstrappingSSH, .connectingUDP, .reconnecting:
            return .connecting
        case .connected:
            return .connected
        case .failed:
            return .disconnected
        case .idle, .disconnected:
            return hasResumableManagedSession ? .connected : .idle
        }
    }

    private var hasResumableManagedSession: Bool {
        guard host.sessionPersistenceMode == .managedTmux else { return false }
        guard host.lastConnectedAt != nil else { return false }
        guard host.tmuxSetupConsent != .declined else { return false }

        guard let persistenceOutcome else { return false }
        switch persistenceOutcome {
        case .managedTmuxActive:
            return true
        case .fallbackPlainShell:
            return false
        }
    }
}

private struct HostEditorContext: Identifiable {
    enum Mode {
        case create
        case edit(HostProfile)
    }

    let id = UUID()
    let mode: Mode

    var host: HostProfile? {
        switch mode {
        case .create:
            return nil
        case .edit(let host):
            return host
        }
    }
}

#Preview {
    let previewDeps = AppEnvironment.makePreviewDependencies()
    HostsListView(
        hostRepository: previewDeps.hostRepository,
        keyStore: previewDeps.keyStore,
        connectionManager: previewDeps.connectionManager
    )
}
