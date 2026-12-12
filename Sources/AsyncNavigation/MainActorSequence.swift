import Foundation

// Isolated deinits can crash in synchronous UI callbacks with task-local values on older runtimes.
// https://github.com/swiftlang/swift/issues/88036
// Finish immediately on the main thread and transfer only the cleanup work if released elsewhere.
func performMainActorCleanup(_ cleanup: @escaping @MainActor @Sendable () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated { cleanup() }
    }
    else {
        Task { @MainActor in cleanup() }
    }
}

/// A sequence whose iterator and elements remain on the main actor.
/// Each iterator represents an independent subscription.
@MainActor
public struct MainActorSequence<Element>: @MainActor AsyncSequence {
    public typealias Failure = Never
    private let makeIterator: @MainActor () -> Iterator

    public init(_ makeNext: @escaping @MainActor () -> (@MainActor () async -> Element?)) {
        makeIterator = { Iterator(next: makeNext()) }
    }

    @MainActor
    public struct Iterator: @MainActor AsyncIteratorProtocol {
        public typealias Failure = Never
        private let nextValue: @MainActor () async -> Element?

        fileprivate init(next: @escaping @MainActor () async -> Element?) {
            nextValue = next
        }

        public mutating func next() async -> Element? {
            guard !Task.isCancelled else { return nil }
            let value = await nextValue()
            guard !Task.isCancelled else { return nil }
            return value
        }
    }

    public func makeAsyncIterator() -> Iterator { makeIterator() }

    public func first(where predicate: (Element) -> Bool) async -> Element? {
        for await element in self {
            if predicate(element) { return element }
        }
        return nil
    }

    public func map<Value>(_ transform: @escaping @MainActor (Element) -> Value) -> MainActorSequence<Value> {
        MainActorSequence<Value> {
            var iterator = makeAsyncIterator()
            return { await iterator.next().map(transform) }
        }
    }
}

/// Buffers every value for each active iterator without transferring the payload off the main actor.
@MainActor
public final class MainActorValueSource<Element> {
    @MainActor
    private final class Value {
        let element: Element
        init(_ element: Element) { self.element = element }
    }

    @MainActor
    private final class Subscription {
        var iterator: AsyncStream<Value>.Iterator
        let cancel: @MainActor @Sendable () -> Void

        init(_ stream: AsyncStream<Value>, cancel: @escaping @MainActor @Sendable () -> Void) {
            iterator = stream.makeAsyncIterator()
            self.cancel = cancel
        }

        deinit { performMainActorCleanup(cancel) }

        func next() async -> Element? {
            // Copying the iterator avoids overlapping access when cancellation removes the subscription.
            var iterator = iterator
            let value = await iterator.next(isolation: MainActor.shared)
            self.iterator = iterator
            return value?.element
        }
    }

    // This storage can outlive the source until the main actor releases its non-Sendable payload.
    @MainActor
    private final class Storage {
        var continuations: [UUID: AsyncStream<Value>.Continuation] = [:]
        var latest: Value?

        func finish() {
            latest = nil
            let active = continuations.values
            continuations.removeAll()
            for continuation in active { continuation.finish() }
        }
    }

    private let storage = Storage()
    public private(set) var isFinished = false

    public init() {}

    public init(initialValue: Element) { storage.latest = Value(initialValue) }

    deinit {
        if !isFinished { performMainActorCleanup { [storage] in storage.finish() } }
    }

    public var values: MainActorSequence<Element> {
        MainActorSequence { [weak self] in
            let (stream, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .unbounded)
            let id = UUID()
            if let self, !self.isFinished {
                self.storage.continuations[id] = continuation
                if let latest = self.storage.latest { continuation.yield(latest) }
            }
            else {
                continuation.finish()
            }
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.storage.continuations.removeValue(forKey: id) }
            }
            let subscription = Subscription(stream) { [weak self] in
                self?.storage.continuations.removeValue(forKey: id)?.finish()
            }
            return { await subscription.next() }
        }
    }

    public func send(_ element: Element) {
        guard !isFinished else { return }
        let value = Value(element)
        if storage.latest != nil { storage.latest = value }
        for continuation in storage.continuations.values { continuation.yield(value) }
    }

    public func finish() {
        guard !isFinished else { return }
        isFinished = true
        storage.finish()
    }
}
