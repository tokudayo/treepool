import Foundation

/// Maps items in order on a bounded set of threads. Every item finishes before the first error is thrown.
/// Dedicated threads keep blocking subprocess waits off the shared dispatch pool.
func concurrentMap<Item: Sendable, Output: Sendable>(
    _ items: [Item],
    limit: Int = 8,
    _ transform: @escaping @Sendable (Item) throws -> Output
) throws -> [Output] {
    guard items.count > 1 else { return try items.map(transform) }
    let work = ConcurrentWork(items: items, transform: transform)
    let group = DispatchGroup()
    for _ in 0..<min(limit, items.count) {
        group.enter()
        Thread {
            work.drain()
            group.leave()
        }.start()
    }
    group.wait()
    return try work.results.map { try $0!.get() }
}

private final class ConcurrentWork<Item: Sendable, Output: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let items: [Item]
    private let transform: @Sendable (Item) throws -> Output
    private var next = 0
    private(set) var results: [Result<Output, Error>?]

    init(items: [Item], transform: @escaping @Sendable (Item) throws -> Output) {
        self.items = items
        self.transform = transform
        results = Array(repeating: nil, count: items.count)
    }

    func drain() {
        while let index = claim() {
            let result = Result { try transform(items[index]) }
            lock.withLock { results[index] = result }
        }
    }

    private func claim() -> Int? {
        lock.withLock {
            guard next < items.count else { return nil }
            defer { next += 1 }
            return next
        }
    }
}
