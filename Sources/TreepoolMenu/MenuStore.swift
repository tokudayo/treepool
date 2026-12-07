#if os(macOS)
import AppKit
import SwiftUI
import TreepoolCore
import UniformTypeIdentifiers

@MainActor
final class MenuStore: ObservableObject {
    @Published private(set) var repositories: [RepositoryEntry] = []
    @Published private(set) var expandedRepositoryIDs: Set<String> = []
    @Published private(set) var isAddingRepository = false
    @Published var errorMessage: String?
    @Published var openApplications: [OpenApplication] = []
    @Published private(set) var releasingPaths: Set<String> = []

    private let manager = TreepoolManager()
    private let defaults: UserDefaults
    private let defaultsKey = "favoriteRepositories"
    private let openApplicationsDefaultsKey = "openWithApplicationPaths"
    private let defaultApplicationBundleIdentifier = "com.apple.finder"
    private var pendingRefreshPaths: Set<String> = []
    private var refreshingPath: String?
    private var priorityRefreshPath: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        loadOpenApplications()
        repositories = favoritePaths.map { RepositoryEntry(path: $0) }
        refresh()
    }

    func refresh() {
        pendingRefreshPaths.formUnion(repositories.map(\.path).filter { $0 != refreshingPath })
        startNextRefresh()
    }

    func refreshRepository(_ path: String) {
        enqueueRefresh(path, afterCurrent: false)
    }

    func toggleRepository(_ path: String) {
        if expandedRepositoryIDs.remove(path) == nil {
            expandedRepositoryIDs.insert(path)
            refreshRepository(path)
        }
    }

    private func enqueueRefresh(_ path: String, afterCurrent: Bool) {
        guard repositories.contains(where: { $0.path == path }), afterCurrent || refreshingPath != path else { return }
        pendingRefreshPaths.insert(path)
        priorityRefreshPath = path
        startNextRefresh()
    }

    private func startNextRefresh() {
        guard refreshingPath == nil else { return }
        let queued = repositories.map(\.path).filter { pendingRefreshPaths.contains($0) }
        let priority = priorityRefreshPath.flatMap { pendingRefreshPaths.contains($0) ? $0 : nil }
        guard let path = priority ?? queued.first(where: expandedRepositoryIDs.contains) ?? queued.first else { return }
        pendingRefreshPaths.remove(path)
        if priorityRefreshPath == path { priorityRefreshPath = nil }
        refreshingPath = path
        let manager = manager

        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result {
                let context = try manager.context(at: URL(fileURLWithPath: path))
                return RepositorySnapshot(
                    path: path,
                    context: context,
                    worktrees: try manager.list(in: context)
                )
            }
            await self?.finishRefresh(path, result: result)
        }
    }

    private func finishRefresh(_ path: String, result: Result<RepositorySnapshot, any Error>) {
        if !pendingRefreshPaths.contains(path), let index = repositories.firstIndex(where: { $0.path == path }) {
            var repository = repositories[index]
            switch result {
            case .success(let snapshot):
                repository.snapshot = snapshot
                repository.refreshError = nil
            case .failure(let error):
                repository.refreshError = String(describing: error)
            }
            repositories[index] = repository
        }
        refreshingPath = nil
        startNextRefresh()
    }

    func addRepository() {
        guard !isAddingRepository else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a repository configured with Treepool"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        isAddingRepository = true
        let manager = manager
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try manager.context(at: url) }
            }.value
            guard let self else { return }
            self.isAddingRepository = false
            switch result {
            case .success(let context):
                self.addFavorite(context.mainRoot.path)
            case .failure(TreepoolError.missingConfig):
                self.errorMessage = "This repository is not configured. Run 'twt init' in the repository, then add it again."
            case .failure(let error):
                self.errorMessage = String(describing: error)
            }
        }
    }

    func removeRepository(_ path: String) {
        repositories.removeAll { $0.path == path }
        expandedRepositoryIDs.remove(path)
        pendingRefreshPaths.remove(path)
        if priorityRefreshPath == path { priorityRefreshPath = nil }
        saveFavorites()
    }

    func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    func canRelease(_ slot: WorktreeInfo) -> Bool {
        slot.isPoolSlot && slot.exists && !slot.detached
    }

    func requestRelease(
        _ slot: WorktreeInfo,
        in repository: RepositorySnapshot,
        window: NSWindow,
        completion: @escaping @MainActor () -> Void
    ) {
        guard !releasingPaths.contains(slot.path) else {
            completion()
            return
        }
        let manager = manager
        Task { [weak self] in
            do {
                let current = try await Task.detached(priority: .userInitiated) {
                    try manager.worktree(atPath: slot.path, in: repository.context)
                }.value
                guard let self, self.canRelease(current), let branch = current.branch, window.isVisible else {
                    completion()
                    self?.refreshRepository(repository.path)
                    return
                }
                self.presentReleaseConfirmation(current, branch: branch, in: repository, window: window, completion: completion)
            } catch {
                self?.errorMessage = String(describing: error)
                self?.refreshRepository(repository.path)
                completion()
            }
        }
    }

    private func presentReleaseConfirmation(
        _ current: WorktreeInfo,
        branch: String,
        in repository: RepositorySnapshot,
        window: NSWindow,
        completion: @escaping @MainActor () -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = current.clean ? "Release \(current.name)?" : "Force release \(current.name)?"
        alert.informativeText = if !current.clean {
            "'\(branch)' has uncommitted changes. Force Release permanently discards unstaged changes to tracked files and returns the slot to the pool. Staged changes and untracked files block release and are kept. The branch and its commits are kept."
        } else {
            "The slot detaches from '\(branch)' and returns to the pool. The branch and its commits are kept."
        }
        alert.alertStyle = .warning
        if current.clean {
            alert.addButton(withTitle: "Release Slot")
            alert.addButton(withTitle: "Abort")
        } else {
            alert.addButton(withTitle: "Abort")
            alert.addButton(withTitle: "Force Release")
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            completion()
            guard response == (current.clean ? .alertFirstButtonReturn : .alertSecondButtonReturn) else { return }
            self?.release(current, branch: branch, in: repository, force: !current.clean)
        }
    }

    @discardableResult
    func configureOpenApplications() -> Bool {
        let panel = NSOpenPanel()
        panel.title = "Choose applications for Open In"
        panel.message = "The selected applications will be added for every Treepool worktree."
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return false }
        saveOpenApplications(openApplications.map(\.url) + panel.urls)
        return true
    }

    func removeOpenApplications(identifiedBy ids: Set<OpenApplication.ID>) {
        let remaining = openApplications.filter { !ids.contains($0.id) }.map(\.url)
        if remaining.isEmpty,
           let finder = NSWorkspace.shared.urlForApplication(
               withBundleIdentifier: defaultApplicationBundleIdentifier
           ) {
            saveOpenApplications([finder])
        } else {
            saveOpenApplications(remaining)
        }
    }

    func open(_ directory: URL, with application: OpenApplication) {
        NSWorkspace.shared.open(
            [directory],
            withApplicationAt: application.url,
            configuration: .init()
        ) { [weak self] _, error in
            guard let error else { return }
            let message = "Could not open \(directory.lastPathComponent) in \(application.name): \(error.localizedDescription)"
            Task { @MainActor in self?.errorMessage = message }
        }
    }

    private func addFavorite(_ path: String) {
        if !repositories.contains(where: { $0.path == path }) {
            repositories.append(RepositoryEntry(path: path))
            saveFavorites()
        }
        enqueueRefresh(path, afterCurrent: true)
    }

    private func saveFavorites() {
        defaults.set(repositories.map(\.path), forKey: defaultsKey)
    }

    private func release(_ slot: WorktreeInfo, branch: String, in repository: RepositorySnapshot, force: Bool) {
        guard releasingPaths.insert(slot.path).inserted else { return }
        let manager = manager
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let context = try manager.context(at: repository.context.mainRoot)
                let released = try manager.release(atPath: slot.path, expectingBranch: branch, in: context, force: force)
                await self?.finishRelease(path: slot.path, in: repository, released: released, message: nil)
            } catch {
                await self?.finishRelease(path: slot.path, in: repository, released: nil, message: String(describing: error))
            }
        }
    }

    private func finishRelease(path: String, in repository: RepositorySnapshot, released: WorktreeInfo?, message: String?) {
        releasingPaths.remove(path)
        if let message { errorMessage = message }
        let repositoryPath = repository.path
        if let released, let index = repositories.firstIndex(where: { $0.path == repositoryPath }),
           let snapshot = repositories[index].snapshot {
            repositories[index].snapshot = RepositorySnapshot(
                path: repositoryPath,
                context: snapshot.context,
                worktrees: snapshot.worktrees.map { $0.path == released.path ? released : $0 }
            )
        }
        enqueueRefresh(repositoryPath, afterCurrent: true)
    }

    private func loadOpenApplications() {
        if let paths = defaults.stringArray(forKey: openApplicationsDefaultsKey) {
            openApplications = applications(at: paths.map(URL.init(fileURLWithPath:)))
            return
        }
        let defaults = [defaultApplicationBundleIdentifier].compactMap {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
        }
        saveOpenApplications(defaults)
    }

    private func saveOpenApplications(_ urls: [URL]) {
        let applications = applications(at: urls)
        defaults.set(applications.map(\.url.path), forKey: openApplicationsDefaultsKey)
        openApplications = applications
    }

    private func applications(at urls: [URL]) -> [OpenApplication] {
        Array(Set(urls.map(\.standardizedFileURL)))
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .map(OpenApplication.init(url:))
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var favoritePaths: [String] {
        defaults.stringArray(forKey: defaultsKey) ?? []
    }
}
#endif
