#if os(macOS)
import Foundation
import TreepoolCore

struct RepositorySnapshot: Sendable {
    let path: String
    let context: RepositoryContext
    let worktrees: [WorktreeInfo]
}

struct RepositoryEntry: Identifiable {
    let path: String
    var snapshot: RepositorySnapshot?
    var refreshError: String?
    var id: String { path }
}

struct OpenApplication: Identifiable, Hashable {
    let url: URL

    var id: String { url.path }
    var name: String { url.deletingPathExtension().lastPathComponent }
}
#endif
