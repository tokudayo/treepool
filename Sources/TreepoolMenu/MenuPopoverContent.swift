#if os(macOS)
import AppKit
import SwiftUI
import TreepoolCore

struct MenuPopoverContent: View {
    @ObservedObject var store: MenuStore
    let requestRelease: (WorktreeInfo, RepositorySnapshot) -> Void
    @State private var hoveredRepositoryID: String?
    @State private var isManagingOpenApplications = false

    @ViewBuilder
    var body: some View {
        VStack(spacing: 0) {
            repositoryList
            if let error = store.errorMessage { errorBanner(error) }
            Divider()
            footer
        }
        .frame(width: 340)
        .sheet(isPresented: $isManagingOpenApplications) {
            OpenApplicationManager(
                store: store,
                isPresented: $isManagingOpenApplications
            )
        }
    }

    @ViewBuilder
    private var repositoryList: some View {
        if store.repositories.isEmpty {
            ContentUnavailableView(
                "No repositories yet",
                systemImage: "folder.badge.plus",
                description: Text("Add a repository to see its worktree pool.")
            )
            .frame(width: 340, height: 180)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(store.repositories, content: repositorySection)
                }
                .padding(14)
            }
            .frame(maxHeight: 420)
        }
    }

    private func errorBanner(_ error: String) -> some View {
        Group {
            Divider()
            HStack {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Dismiss", systemImage: "xmark") { store.errorMessage = nil }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
            }
            .padding(12)
        }
    }

    private func repositoryRefreshError(_ message: String, for repository: RepositoryEntry) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(repository.snapshot == nil ? "Refresh failed" : "Showing last known status")
                    .font(.subheadline.weight(.medium))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(message)
            }
            Spacer()
            Button("Retry") { store.refreshRepository(repository.path) }
        }
        .padding(10)
        .background(.quaternary.opacity(0.7), in: .rect(cornerRadius: 8))
    }

    private func repositorySection(_ repository: RepositoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            repositoryHeader(repository)
            if let message = repository.refreshError {
                repositoryRefreshError(message, for: repository)
            }
            if store.expandedRepositoryIDs.contains(repository.id) {
                if let snapshot = repository.snapshot {
                    ForEach(snapshot.worktrees) { slot in
                        worktreeRow(slot, in: snapshot)
                    }
                } else if repository.refreshError == nil {
                    ProgressView("Loading worktrees…")
                        .controlSize(.small)
                        .padding(.horizontal, 10)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func repositoryHeader(_ repository: RepositoryEntry) -> some View {
        ZStack(alignment: .trailing) {
            Button {
                store.toggleRepository(repository.id)
            } label: {
                Color.clear.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(store.expandedRepositoryIDs.contains(repository.id) ? "Hide worktrees" : "Show worktrees")
            .frame(maxWidth: .infinity, minHeight: 40)
            .contentShape(Rectangle())

            HStack(spacing: 8) {
                Image(systemName: "folder.fill").foregroundStyle(.secondary)
                Text(URL(fileURLWithPath: repository.path).lastPathComponent)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer()
            }
            .padding(.leading, 10)
            .padding(.trailing, 56)
            .allowsHitTesting(false)

            Menu {
                Button("Remove Repository", role: .destructive) { store.removeRepository(repository.path) }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .padding(.trailing, 8)
        }
        .frame(maxWidth: .infinity, minHeight: 40)
        .contentShape(Rectangle())
        .background(repositoryHeaderBackground(repository), in: .rect(cornerRadius: 10))
        .onHover { hoveredRepositoryID = $0 ? repository.id : nil }
    }

    private func worktreeRow(_ slot: WorktreeInfo, in repository: RepositorySnapshot) -> some View {
        HStack(spacing: 10) {
            Image(systemName: statusIcon(for: slot))
                .foregroundStyle(statusColor(for: slot))
                .font(.body.weight(.medium))
                .frame(width: 16)

            Button {
                reveal(slot.path)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(slot.name).font(.subheadline).foregroundStyle(.primary)
                    Text(slot.branch ?? "Idle").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .help("Reveal in Finder")

            Text(store.releasingPaths.contains(slot.path) ? "Releasing…" : statusLabel(for: slot))
                .font(.caption2.weight(.medium))
                .foregroundStyle(statusColor(for: slot))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(statusColor(for: slot).opacity(0.12), in: Capsule())

            slotActions(slot, in: repository)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.7), in: .rect(cornerRadius: 8))
    }

    private func slotActions(_ slot: WorktreeInfo, in repository: RepositorySnapshot) -> some View {
        Menu {
            Button("Reveal in Finder") { reveal(slot.path) }
            Button("Copy Path") { store.copyPath(slot.path) }
            Divider()
            Section("Open In") {
                if store.openApplications.isEmpty {
                    Text("No applications configured")
                } else {
                    ForEach(store.openApplications) { application in
                        Button(application.name) {
                            store.open(URL(fileURLWithPath: slot.path), with: application)
                        }
                    }
                }
            }
            Divider()
            Button("Configure Apps…") { isManagingOpenApplications = true }
            if store.canRelease(slot) {
                Divider()
                Button("Release Slot…", role: .destructive) {
                    requestRelease(slot, repository)
                }
                .disabled(store.releasingPaths.contains(slot.path))
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
    }

    private func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private func repositoryHeaderBackground(_ repository: RepositoryEntry) -> AnyShapeStyle {
        hoveredRepositoryID == repository.id
            ? AnyShapeStyle(.tint.opacity(0.16))
            : AnyShapeStyle(Color.clear)
    }

    private var footer: some View {
        HStack {
            Button("Add Repository…") { store.addRepository() }
                .disabled(store.isAddingRepository)
            Spacer()
            Button(action: store.refresh) { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.plain)
                .help("Refresh now")
            Button("Quit") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
        }
        .font(.subheadline)
        .padding(12)
    }

    private func statusIcon(for slot: WorktreeInfo) -> String {
        slot.exists
            ? (slot.clean
                ? (slot.detached ? "circle" : "checkmark.circle.fill")
                : "exclamationmark.triangle.fill")
            : "xmark.circle.fill"
    }

    private func statusLabel(for slot: WorktreeInfo) -> String {
        slot.exists ? (slot.clean ? (slot.detached ? "Idle" : "Active") : "Dirty") : "Missing"
    }

    private func statusColor(for slot: WorktreeInfo) -> Color {
        slot.exists ? (slot.clean ? (slot.detached ? .secondary : .green) : .orange) : .red
    }
}
#endif
