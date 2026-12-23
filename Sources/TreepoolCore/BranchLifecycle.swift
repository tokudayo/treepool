import Foundation

extension TreepoolManager {
    public func createBranch(
        _ branch: String,
        from: String,
        in context: RepositoryContext,
        slot requestedSlot: String? = nil
    ) throws -> WorktreeInfo {
        try createBranchWithWarnings(branch, from: from, in: context, slot: requestedSlot).slot
    }

    public func createBranchWithWarnings(
        _ branch: String,
        from: String,
        in context: RepositoryContext,
        slot requestedSlot: String? = nil
    ) throws -> SlotAssignmentResult {
        let lock = try acquireLock(context)
        defer { _ = lock }
        try validateBranchName(branch, context)
        let base = try resolveRef(from, in: context)
        let slot = try assignIdleSlot(
            in: context,
            requestedSlot: requestedSlot,
            fingerprintRef: base
        ) { slotURL in
            try git(["switch", "-c", branch, base], at: slotURL)
        }
        return SlotAssignmentResult(slot: slot.info, warnings: slot.warnings)
    }

    public func switchBranch(
        _ branch: String,
        in context: RepositoryContext,
        slot requestedSlot: String? = nil
    ) throws -> WorktreeInfo {
        try switchBranchWithWarnings(branch, in: context, slot: requestedSlot).slot
    }

    public func switchBranchWithWarnings(
        _ branch: String,
        in context: RepositoryContext,
        slot requestedSlot: String? = nil
    ) throws -> SlotAssignmentResult {
        let lock = try acquireLock(context)
        defer { _ = lock }
        let location = try existingBranch(branch, context: context)
        let slot = try assignIdleSlot(
            in: context,
            requestedSlot: requestedSlot,
            fingerprintRef: location.ref
        ) { slotURL in
            try switchExistingBranch(branch, at: location, slotURL: slotURL)
        }
        return SlotAssignmentResult(slot: slot.info, warnings: slot.warnings)
    }

    /// Resumes an assigned pool branch, switches an existing branch into an idle slot,
    /// or creates a new branch when no matching local or configured-remote branch exists.
    public func startBranch(
        _ branch: String,
        from requestedBase: String? = nil,
        in context: RepositoryContext,
        slot requestedSlot: String? = nil
    ) throws -> SlotStartResult {
        let lock = try acquireLock(context)
        defer { _ = lock }

        var state = try loadState(context)
        let poolSlots = try rawWorktrees(in: context).compactMap { raw -> (name: String, raw: RawWorktree)? in
            slotName(for: URL(fileURLWithPath: raw.path), context: context).map { ($0, raw) }
        }
        if let active = poolSlots.first(where: {
            $0.raw.branch == branch && fileManager.fileExists(atPath: $0.raw.path)
        }) {
            if let requestedSlot {
                let requested = try resolve(requestedSlot, from: poolSlots) {
                    ($0.name, $0.raw.branch, $0.raw.path)
                }
                guard requested.raw.path == active.raw.path else {
                    throw TreepoolError.unsafe(
                        "Branch '\(branch)' is already active in \(active.name), not \(requested.name)."
                    )
                }
            }
            state.slots[active.name, default: SlotState()].lastUsed = Date()
            try saveState(state, context)
            return SlotStartResult(
                action: .resumed,
                slot: try makeInfo(raw: active.raw, context: context, state: state),
                warnings: []
            )
        }

        let location = locateBranch(branch, context: context)
        let targetRef: String
        if let location {
            targetRef = location.ref
        } else {
            try validateNewBranchName(branch, context)
            targetRef = try resolveRef(startBase(requestedBase, context: context), in: context)
        }
        let assigned = try assignIdleSlot(
            in: context,
            state: state,
            requestedSlot: requestedSlot,
            fingerprintRef: targetRef
        ) { slotURL in
            if let location {
                try switchExistingBranch(branch, at: location, slotURL: slotURL)
            } else {
                try git(["switch", "-c", branch, targetRef], at: slotURL)
            }
        }
        return SlotStartResult(
            action: location == nil ? .created : .switched,
            slot: assigned.info,
            warnings: assigned.warnings
        )
    }

    public func release(
        _ query: String,
        in context: RepositoryContext,
        force: Bool = false
    ) throws -> WorktreeInfo {
        try release(in: context, force: force) { state in
            let slots = try rawWorktrees(in: context).compactMap { raw -> (name: String, raw: RawWorktree)? in
                guard let name = slotName(for: URL(fileURLWithPath: raw.path), context: context) else {
                    return nil
                }
                return (name, raw)
            }.sorted {
                (state.slots[$0.name]?.lastUsed ?? .distantPast) > (state.slots[$1.name]?.lastUsed ?? .distantPast)
            }
            return try resolve(query, from: slots) { ($0.name, $0.raw.branch, $0.raw.path) }.raw
        }
    }

    private func release(
        in context: RepositoryContext,
        force: Bool,
        select: (RuntimeState) throws -> RawWorktree
    ) throws -> WorktreeInfo {
        let lock = try acquireLock(context)
        defer { _ = lock }
        var state = try loadState(context)
        let slot = try select(state)
        let slotURL = URL(fileURLWithPath: slot.path)
        guard let name = slotName(for: slotURL, context: context) else {
            throw TreepoolError.unsafe("\(slot.path) is not a managed pool slot.")
        }
        guard !hasUnfinishedOperation(at: slotURL) else {
            throw TreepoolError.unsafe(
                "Refusing to release \(name): finish or abort its rebase, merge, cherry-pick, revert, or bisect first."
            )
        }
        guard !slot.detached else {
            throw TreepoolError.unsafe("\(name) is already idle.")
        }
        guard fileManager.fileExists(atPath: slotURL.path) else {
            throw TreepoolError.unsafe("\(name) is missing from disk.")
        }
        try runHooks(context.config.hooks.preRelease, name: "preRelease", at: slotURL)
        // Hooks may move HEAD; without them the locked snapshot is still current.
        let current = context.config.hooks.preRelease.isEmpty
            ? slot
            : try rawWorktree(atPath: slot.path, in: context)
        var clean = try gitStatusClean(at: slotURL)
        if force, !clean {
            try discardUnstagedChanges(at: slotURL, slotName: name)
            clean = try gitStatusClean(at: slotURL)
        }
        guard clean else {
            throw TreepoolError.unsafe(
                "Refusing to release \(name): the worktree has uncommitted changes."
            )
        }
        try git(["switch", "--detach"], at: slotURL)
        state = try loadState(context)
        let released = Date()
        state.slots[name, default: SlotState()].lastUsed = released
        try saveState(state, context)
        return WorktreeInfo(
            name: name,
            path: current.path,
            branch: nil,
            head: current.head,
            detached: true,
            clean: true,
            busy: false,
            lastUsed: released,
            isPoolSlot: true,
            exists: true
        )
    }

    /// Releases the managed pool slot containing `directory`.
    public func releaseCurrent(
        at directory: URL,
        in context: RepositoryContext,
        force: Bool = false
    ) throws -> WorktreeInfo {
        let metadata = try gitMetadata(at: directory)
        guard metadata.mainRoot == context.mainRoot else { throw TreepoolError.notRepository }
        guard slotName(for: metadata.worktreeRoot, context: context) != nil else {
            throw TreepoolError.unsafe(
                "The current directory is not a managed pool slot. Pass a branch, slot, or path to release a slot."
            )
        }
        return try release(metadata.worktreeRoot.path, in: context, force: force)
    }
}

private enum BranchLocation {
    case local(String)
    case remote(String)

    var ref: String {
        switch self {
        case .local(let ref), .remote(let ref): ref
        }
    }
}

private struct AssignedSlot {
    let info: WorktreeInfo
    let warnings: [String]
}

extension TreepoolManager {
    private func discardUnstagedChanges(at directory: URL, slotName: String) throws {
        let staged = try ProcessRunner.run(
            "git", ["diff", "--cached", "--ita-visible-in-index", "--quiet", "--exit-code"],
            directory: directory,
            allowFailure: true
        )
        guard staged.status == 0 else {
            throw TreepoolError.unsafe(
                "Refusing to force release \(slotName): staged or intent-to-add changes must be committed or resolved first."
            )
        }
        guard try gitOutput(["ls-files", "--others", "--exclude-standard"], at: directory).isEmpty else {
            throw TreepoolError.unsafe(
                "Refusing to force release \(slotName): untracked files must be committed or removed first."
            )
        }
        try git(["restore", "--worktree", "--", "."], at: directory)
    }

    private func assignIdleSlot(
        in context: RepositoryContext,
        state initialState: RuntimeState? = nil,
        requestedSlot: String?,
        fingerprintRef: String?,
        checkout: (URL) throws -> Void
    ) throws -> AssignedSlot {
        var state = try initialState ?? loadState(context)
        let slot = try selectIdleSlot(
            context,
            state,
            requestedSlot: requestedSlot,
            fingerprintRef: fingerprintRef
        )
        let slotURL = URL(fileURLWithPath: slot.path)
        try checkout(slotURL)
        let warnings = try copyConfiguredFiles(
            from: context.mainRoot,
            to: slotURL,
            patterns: context.config.copyPatterns
        )
        state.slots[slot.name, default: SlotState()].lastUsed = Date()
        try saveState(state, context)
        try runHooks(context.config.hooks.postAssign, name: "postAssign", at: slotURL)
        return AssignedSlot(
            info: try info(forPath: slot.path, context: context, state: state),
            warnings: warnings
        )
    }

    private func switchExistingBranch(
        _ branch: String,
        at location: BranchLocation,
        slotURL: URL
    ) throws {
        switch location {
        case .local:
            try git(["switch", branch], at: slotURL)
        case .remote(let ref):
            try git(["switch", "--track", "-c", branch, ref], at: slotURL)
        }
    }

    private func locateBranch(_ branch: String, context: RepositoryContext) -> BranchLocation? {
        if refExists("refs/heads/\(branch)", context: context) { return .local(branch) }
        let remote = "\(context.config.remote)/\(branch)"
        return refExists("refs/remotes/\(remote)", context: context) ? .remote(remote) : nil
    }

    private func existingBranch(_ branch: String, context: RepositoryContext) throws -> BranchLocation {
        guard let location = locateBranch(branch, context: context) else {
            throw TreepoolError.git(
                "branch '\(branch)' does not exist locally or on \(context.config.remote)"
            )
        }
        return location
    }

    private func startBase(_ requestedBase: String?, context: RepositoryContext) throws -> String {
        let requested = requestedBase?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let requested, !requested.isEmpty { return requested }
        let configured = context.config.baseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !configured.isEmpty else {
            throw TreepoolError.invalidConfig("baseBranch is empty; pass '--from REF' to 'twt start'")
        }
        return configured
    }
}
