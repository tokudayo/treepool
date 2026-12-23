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
        let assigned = try withLock(context) {
            try validateBranchName(branch, context)
            let base = try resolveRef(from, in: context)
            return try assignIdleSlot(
                to: branch,
                in: context,
                requestedSlot: requestedSlot,
                fingerprintRef: base
            ) { slotURL in
                try createAndSwitch(to: branch, from: base, at: slotURL)
            }
        }
        return try finishSetup(assigned, in: context)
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
        let assigned = try withLock(context) {
            let location = try existingBranch(branch, context: context)
            return try assignIdleSlot(
                to: branch,
                in: context,
                requestedSlot: requestedSlot,
                fingerprintRef: location.ref
            ) { slotURL in
                try switchExistingBranch(branch, at: location, slotURL: slotURL)
            }
        }
        return try finishSetup(assigned, in: context)
    }

    /// Resumes an assigned pool branch, switches an existing branch into an idle slot,
    /// or creates a new branch when no matching local or configured-remote branch exists.
    public func startBranch(
        _ branch: String,
        from requestedBase: String? = nil,
        in context: RepositoryContext,
        slot requestedSlot: String? = nil
    ) throws -> SlotStartResult {
        let (action, assigned) = try withLock(context) {
            try prepareStart(branch, from: requestedBase, in: context, slot: requestedSlot)
        }
        let result = try finishSetup(assigned, in: context)
        return SlotStartResult(action: action, slot: result.slot, warnings: result.warnings)
    }

    private func prepareStart(
        _ branch: String,
        from requestedBase: String?,
        in context: RepositoryContext,
        slot requestedSlot: String?
    ) throws -> (SlotStartAction, AssignedSlot) {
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
            let setup = try SlotSetup(slot: active.name, context: context)
            state.slots[active.name, default: SlotState()].lastUsed = Date()
            try saveState(state, context)
            return (.resumed, AssignedSlot(path: active.raw.path, branch: branch, setup: setup, warnings: []))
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
            to: branch,
            in: context,
            state: state,
            requestedSlot: requestedSlot,
            fingerprintRef: targetRef
        ) { slotURL in
            if let location {
                try switchExistingBranch(branch, at: location, slotURL: slotURL)
            } else {
                try createAndSwitch(to: branch, from: targetRef, at: slotURL)
            }
        }
        return (location == nil ? .created : .switched, assigned)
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
        // Held until the release completes, so setup cannot be running in this slot.
        let setup = try SlotSetup(slot: name, context: context)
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
            try discardChanges(at: slotURL, slotName: name)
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
        state.slots[name] = SlotState(lastUsed: released, idleHead: current.head)
        try saveState(state, context)
        try setup.clear()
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

/// A slot holding its branch, with setup still reserved and possibly unfinished.
private struct AssignedSlot {
    let path: String
    let branch: String
    let setup: SlotSetup
    let warnings: [String]
}

extension TreepoolManager {
    /// Discards everything Git reports as uncommitted. Ignored files stay, as they do for a clean release.
    private func discardChanges(at directory: URL, slotName: String) throws {
        // 'git reset' and 'git clean' leave submodules dirty, so refuse before discarding anything else.
        let status = try gitOutput(["status", "--porcelain=v2", "--untracked-files=no"], at: directory)
        let changesSubmodule = status.split(separator: "\n").contains { line in
            let fields = line.split(separator: " ", maxSplits: 3)
            return fields.count > 2 && ["1", "2", "u"].contains(fields[0]) && fields[2].hasPrefix("S")
        }
        guard !changesSubmodule else {
            throw TreepoolError.unsafe(
                "Refusing to force release \(slotName): commit or discard its submodule changes first."
            )
        }
        try git(["reset", "--quiet", "--hard"], at: directory)
        // The second '-f' covers untracked nested repositories, which would otherwise keep the slot dirty.
        try git(["clean", "--quiet", "-ffd"], at: directory)
    }

    private func withLock<Result>(_ context: RepositoryContext, _ body: () throws -> Result) throws -> Result {
        let lock = try acquireLock(context)
        defer { lock.unlock() }
        return try body()
    }

    private func assignIdleSlot(
        to branch: String,
        in context: RepositoryContext,
        state initialState: RuntimeState? = nil,
        requestedSlot: String?,
        fingerprintRef: String?,
        checkout: (URL) throws -> Void
    ) throws -> AssignedSlot {
        var state = try initialState ?? loadState(context)
        let (slot, warnings) = try selectIdleSlot(
            context,
            state,
            requestedSlot: requestedSlot,
            fingerprintRef: fingerprintRef
        )
        let setup = try SlotSetup(slot: slot.name, context: context)
        // Recorded before checkout so an interruption at any later point is resumed by 'twt start'.
        try setup.save(.init(branch: branch, stage: .copy))
        do {
            try checkout(URL(fileURLWithPath: slot.path))
        } catch {
            try? setup.clear()
            throw error
        }
        state.slots[slot.name] = SlotState(lastUsed: Date())
        try saveState(state, context)
        return AssignedSlot(path: slot.path, branch: branch, setup: setup, warnings: warnings)
    }

    /// Runs outside the repository lock: hooks can take minutes, and the slot reservation already protects them.
    private func finishSetup(_ assigned: AssignedSlot, in context: RepositoryContext) throws -> SlotAssignmentResult {
        defer { assigned.setup.unlock() }
        let slotURL = URL(fileURLWithPath: assigned.path)
        var warnings = assigned.warnings
        if var record = try assigned.setup.pending(for: assigned.branch) {
            if record.stage == .copy {
                warnings += try copyConfiguredFiles(
                    from: context.mainRoot,
                    to: slotURL,
                    patterns: context.config.copyPatterns
                )
                // A retry must not overwrite files edited after a successful copy.
                record.stage = .hooks
                try assigned.setup.save(record)
            }
            try runHooks(context.config.hooks.postAssign, name: "postAssign", at: slotURL)
            try assigned.setup.clear()
        }
        assigned.setup.unlock()
        return SlotAssignmentResult(
            slot: try info(forPath: assigned.path, context: context, state: loadState(context)),
            warnings: warnings
        )
    }

    /// Never tracks the base: 'git pull' on a task branch should not merge from its starting point.
    private func createAndSwitch(to branch: String, from base: String, at slotURL: URL) throws {
        try git(["switch", "--no-track", "-c", branch, base], at: slotURL)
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
