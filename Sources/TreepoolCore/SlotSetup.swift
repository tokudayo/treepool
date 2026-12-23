import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Reserves one slot while its files are copied and its hooks run, so the repository lock can be freed.
/// The lock file also records unfinished setup, which survives a failed hook or an interrupted process.
final class SlotSetup {
    struct Record: Codable {
        enum Stage: String, Codable { case copy, hooks }
        let branch: String
        var stage: Stage
    }

    private let lock: RepositoryLock

    init(slot: String, context: RepositoryContext) throws {
        do {
            // A concurrent 'twt list' may hold the lock for an instant while checking it.
            lock = try RepositoryLock(url: Self.url(slot: slot, context: context), attempts: 5)
        } catch TreepoolError.locked {
            throw TreepoolError.slotSettingUp(slot)
        }
    }

    static func isRunning(slot: String, context: RepositoryContext) -> Bool {
        let descriptor = open(url(slot: slot, context: context).path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_SH | LOCK_NB) != 0
    }

    func pending(for branch: String) throws -> Record? {
        guard let record = try? JSONDecoder().decode(Record.self, from: lock.read()),
              record.branch == branch else { return nil }
        return record
    }

    func save(_ record: Record) throws { try lock.write(JSONEncoder().encode(record)) }
    func clear() throws { try lock.write(Data()) }
    func unlock() { lock.unlock() }

    private static func url(slot: String, context: RepositoryContext) -> URL {
        context.stateDirectory.appendingPathComponent("setup/\(slot).json")
    }
}
