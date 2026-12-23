import Foundation

struct GitMetadata {
    let worktreeRoot: URL
    let mainRoot: URL
    let commonGitDirectory: URL
}

struct RawWorktree: Sendable {
    var path = ""
    var head = ""
    var branch: String?
    var detached = false
}

extension TreepoolManager {
    public func list(in context: RepositoryContext) throws -> [WorktreeInfo] {
        let state = try loadState(context)
        return try concurrentMap(rawWorktrees(in: context)) { raw in
            try self.makeInfo(raw: raw, context: context, state: state)
        }.sorted {
            if $0.path == context.mainRoot.path { return true }
            if $1.path == context.mainRoot.path { return false }
            return ($0.lastUsed ?? .distantPast) > ($1.lastUsed ?? .distantPast)
        }
    }

    func gitMetadata(at directory: URL) throws -> GitMetadata {
        let results = try concurrentMap([
            ["rev-parse", "--is-inside-work-tree", "--path-format=absolute", "--git-common-dir", "--show-toplevel"],
            ["worktree", "list", "--porcelain"],
        ]) { arguments in
            try ProcessRunner.run("git", arguments, directory: directory, allowFailure: true)
        }
        let paths = results[0].stdout.components(separatedBy: "\n")
        guard results.allSatisfy({ $0.status == 0 }), paths.count == 3, paths[0] == "true",
              let first = results[1].stdout.split(separator: "\n").first,
              first.hasPrefix("worktree ") else {
            throw TreepoolError.notRepository
        }
        return GitMetadata(
            worktreeRoot: URL(fileURLWithPath: paths[2]).standardizedFileURL,
            mainRoot: URL(
                fileURLWithPath: String(first.dropFirst("worktree ".count))
            ).standardizedFileURL,
            commonGitDirectory: URL(fileURLWithPath: paths[1]).standardizedFileURL
        )
    }

    /// Git reports a worktree as detached during a rebase or bisect, so detached alone does not mean idle.
    func hasUnfinishedOperation(at worktree: URL) -> Bool {
        let dotGit = worktree.appendingPathComponent(".git")
        var gitDirectory = dotGit
        if let link = try? String(contentsOf: dotGit, encoding: .utf8), link.hasPrefix("gitdir: ") {
            let path = link.dropFirst("gitdir: ".count).trimmingCharacters(in: .newlines)
            gitDirectory = path.hasPrefix("/")
                ? URL(fileURLWithPath: path)
                : worktree.appendingPathComponent(path)
        }
        return [
            "rebase-merge", "rebase-apply", "sequencer", "MERGE_HEAD",
            "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG",
        ].contains { fileManager.fileExists(atPath: gitDirectory.appendingPathComponent($0).path) }
    }

    func detectBaseBranch(at root: URL) -> String {
        let symbolic = try? gitOutput(
            ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
            at: root
        )
        if let symbolic {
            let prefix = "origin/"
            return symbolic.hasPrefix(prefix) ? String(symbolic.dropFirst(prefix.count)) : symbolic
        }
        if refExists("refs/heads/main", at: root) { return "main" }
        if refExists("refs/heads/master", at: root) { return "master" }
        return (try? gitOutput(["branch", "--show-current"], at: root)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "main"
    }

    func rawWorktrees(in context: RepositoryContext) throws -> [RawWorktree] {
        let output = try gitOutput(["worktree", "list", "--porcelain"], at: context.mainRoot)
        var result: [RawWorktree] = []
        var current: RawWorktree?
        for line in output.components(separatedBy: .newlines) + [""] {
            if line.isEmpty {
                if let current { result.append(current) }
                current = nil
            } else if line.hasPrefix("worktree ") {
                current = RawWorktree(path: String(line.dropFirst(9)))
            } else if line.hasPrefix("HEAD ") {
                current?.head = String(line.dropFirst(5))
            } else if line.hasPrefix("branch refs/heads/") {
                current?.branch = String(line.dropFirst("branch refs/heads/".count))
            } else if line == "detached" {
                current?.detached = true
            }
        }
        return result
    }

    func makeInfo(
        raw: RawWorktree,
        context: RepositoryContext,
        state: RuntimeState
    ) throws -> WorktreeInfo {
        let url = URL(fileURLWithPath: raw.path)
        let slot = slotName(for: url, context: context)
        let name = slot ?? (
            url.standardizedFileURL.path == context.mainRoot.standardizedFileURL.path
                ? context.mainRoot.lastPathComponent
                : url.lastPathComponent
        )
        let exists = fileManager.fileExists(atPath: raw.path)
        return WorktreeInfo(
            name: name,
            path: raw.path,
            branch: raw.branch,
            head: raw.head,
            detached: raw.detached,
            clean: exists ? try gitStatusClean(at: url) : false,
            busy: hasUnfinishedOperation(at: url)
                || slot.map { SlotSetup.isRunning(slot: $0, context: context) } ?? false,
            lastUsed: state.slots[name]?.lastUsed,
            isPoolSlot: slot != nil,
            exists: exists
        )
    }

    func info(
        forPath path: String,
        context: RepositoryContext,
        state: RuntimeState
    ) throws -> WorktreeInfo {
        let raw = try rawWorktree(atPath: path, in: context)
        return try makeInfo(raw: raw, context: context, state: state)
    }

    func rawWorktree(atPath path: String, in context: RepositoryContext) throws -> RawWorktree {
        let expected = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let raw = try rawWorktrees(in: context).first(where: {
            URL(fileURLWithPath: $0.path).standardizedFileURL.path == expected
        }) else {
            throw TreepoolError.noMatch(path)
        }
        return raw
    }

    func selectIdleSlot(
        _ context: RepositoryContext,
        _ state: RuntimeState,
        requestedSlot: String? = nil,
        fingerprintRef: String? = nil
    ) throws -> (slot: WorktreeInfo, warnings: [String]) {
        let slots = try rawWorktrees(in: context).compactMap { raw -> (name: String, raw: RawWorktree)? in
            slotName(for: URL(fileURLWithPath: raw.path), context: context).map { ($0, raw) }
        }
        if let requestedSlot {
            let requested = try resolve(requestedSlot, from: slots) { ($0.name, $0.raw.branch, $0.raw.path) }
            let slot = try makeInfo(raw: requested.raw, context: context, state: state)
            guard slot.exists, slot.detached, slot.clean, !slot.busy else {
                throw TreepoolError.unsafe("Requested slot \(slot.name) is not clean and detached.")
            }
            guard try !hasStrandedCommits(slot, context: context, state: state) else {
                throw TreepoolError.unsafe(
                    "Requested slot \(slot.name) has commits that are not on any branch. Create a branch for them first."
                )
            }
            return (slot, [])
        }
        let detached = slots.filter(\.raw.detached).enumerated().sorted {
            let left = state.slots[$0.element.name]?.lastUsed ?? .distantPast
            let right = state.slots[$1.element.name]?.lastUsed ?? .distantPast
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element.raw)

        if let fingerprint = try normalizedFingerprint(context.config.fingerprint), let fingerprintRef {
            let idleSlots = try concurrentMap(detached) { raw in
                try self.makeInfo(raw: raw, context: context, state: state)
            }.filter { $0.clean && !$0.busy }
            let stranded = try concurrentMap(idleSlots) { slot in
                try self.hasStrandedCommits(slot, context: context, state: state)
            }
            let reusable = zip(idleSlots, stranded).filter { !$0.1 }.map(\.0)
            let skipped = zip(idleSlots, stranded).filter(\.1).map(\.0.name)
            guard let oldest = reusable.first else { throw unavailable(skipped) }
            let selected = try selectFingerprintSlot(
                from: reusable,
                targetRef: fingerprintRef,
                fingerprint: fingerprint,
                context: context
            ) ?? oldest
            return (selected, strandedWarnings(skipped))
        }
        // The oldest slot is usually clean, so inspect one at a time instead of scanning the pool.
        var skipped: [String] = []
        for raw in detached {
            let slot = try makeInfo(raw: raw, context: context, state: state)
            guard slot.clean, !slot.busy else { continue }
            if try hasStrandedCommits(slot, context: context, state: state) {
                skipped.append(slot.name)
            } else {
                return (slot, strandedWarnings(skipped))
            }
        }
        throw unavailable(skipped)
    }

    /// Reusing a detached slot abandons commits that no branch, tag, or remote ref reaches.
    /// The commit Treepool itself left there is exempt, because its branch may since have been deleted.
    private func hasStrandedCommits(
        _ slot: WorktreeInfo,
        context: RepositoryContext,
        state: RuntimeState
    ) throws -> Bool {
        let idleHead = state.slots[slot.name]?.idleHead
        guard slot.head != idleHead else { return false }
        return try !gitOutput(
            ["rev-list", "--ignore-missing", "--max-count=1", slot.head, "--not"]
                + [idleHead].compactMap { $0 } + ["--branches", "--tags", "--remotes"],
            at: context.mainRoot
        ).isEmpty
    }

    private func strandedWarnings(_ slots: [String]) -> [String] {
        slots.map { "Skipped \($0): it has commits that are not on any branch. Create a branch there to keep them." }
    }

    private func unavailable(_ stranded: [String]) -> TreepoolError {
        stranded.isEmpty ? .noAvailableSlot : .strandedCommits(stranded)
    }

    private func selectFingerprintSlot(
        from slots: [WorktreeInfo],
        targetRef: String,
        fingerprint: String,
        context: RepositoryContext
    ) throws -> WorktreeInfo? {
        guard let targetHash = fingerprintHash(
            ref: targetRef, path: fingerprint, context: context
        ) else { return nil }

        let ranked = try concurrentMap(slots) { slot in
            let hash = self.fingerprintHash(ref: slot.head, path: fingerprint, context: context)
            return (
                slot: slot,
                exact: hash == targetHash,
                changes: hash == targetHash
                    ? 0
                    : self.fingerprintChangeCount(
                        from: slot.head,
                        to: targetRef,
                        path: fingerprint,
                        context: context
                    )
            )
        }
        return ranked.min {
            if $0.exact != $1.exact { return $0.exact && !$1.exact }
            if $0.changes != $1.changes { return $0.changes < $1.changes }
            return ($0.slot.lastUsed ?? .distantPast) < ($1.slot.lastUsed ?? .distantPast)
        }?.slot
    }

    private func fingerprintHash(
        ref: String,
        path: String,
        context: RepositoryContext
    ) -> String? {
        let result = try? ProcessRunner.run(
            "git", ["rev-parse", "--verify", "--quiet", "\(ref):\(path)"],
            directory: context.mainRoot,
            allowFailure: true
        )
        guard let result, result.status == 0, !result.stdout.isEmpty else { return nil }
        return result.stdout
    }

    private func fingerprintChangeCount(
        from sourceRef: String,
        to targetRef: String,
        path: String,
        context: RepositoryContext
    ) -> Int {
        let result = try? ProcessRunner.run(
            "git", ["diff", "--numstat", sourceRef, targetRef, "--", path],
            directory: context.mainRoot,
            allowFailure: true
        )
        guard let result, result.status == 0, !result.stdout.isEmpty else { return .max }
        let fields = result.stdout.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 2,
              let additions = Int(fields[0]),
              let deletions = Int(fields[1]) else { return .max }
        let (changes, overflow) = additions.addingReportingOverflow(deletions)
        return overflow ? .max : changes
    }

    func resolve<Item>(
        _ query: String,
        from items: [Item],
        identity: (Item) -> (name: String, branch: String?, path: String)
    ) throws -> Item {
        let lowered = query.lowercased()
        let candidates = items.map { (item: $0, identity: identity($0)) }
        let exact = candidates.filter {
            $0.identity.name.lowercased() == lowered
                || $0.identity.branch?.lowercased() == lowered
                || $0.identity.path.lowercased() == lowered
        }
        if exact.count == 1 { return exact[0].item }
        let matches = candidates.filter {
            $0.identity.name.lowercased().contains(lowered)
                || ($0.identity.branch?.lowercased().contains(lowered) ?? false)
                || $0.identity.path.lowercased().contains(lowered)
        }
        guard !matches.isEmpty else { throw TreepoolError.noMatch(query) }
        guard matches.count == 1 else {
            throw TreepoolError.ambiguous(query, matches.map {
                "\($0.identity.name) (\($0.identity.branch ?? "detached"))"
            })
        }
        return matches[0].item
    }
}
