import Foundation
import Observation
import Synchronization

extension PortableObservationTracking {
    /// A synchronous read and the status of its one-shot observation.
    ///
    /// Discarding this result leaves tracking active. For a noncopyable value,
    /// check ``error`` before consuming ``value``. Once consumed, the result
    /// can no longer report later failures.
    @frozen
    public struct TrackingResult<Value: ~Copyable>: ~Copyable {
        /// The value returned by the read, even if tracking failed.
        public let value: Value

        /// The first tracking failure, including failures during event delivery.
        ///
        /// This can change after the read returns. Keep the result to check for
        /// errors when matching a key path or cancelling a registration.
        public var error: (any Swift.Error)? { failure?.error }

        private let failure: TrackingFailure?

        init(value: consuming Value, failure: TrackingFailure? = nil) {
            self.value = value
            self.failure = failure
        }
    }
}

extension PortableObservationTracking.TrackingResult: Copyable where Value: Copyable {}
extension PortableObservationTracking.TrackingResult: Sendable where Value: Sendable & ~Copyable {}

/// Tracks the observable properties read by `apply` and returns its value and tracking status.
///
/// This function runs `apply` synchronously. If it throws, the same error is
/// propagated and `onChange` won't run. An empty option set requests no events.
///
/// On earlier systems, the first call resolves private APIs synchronously.
/// To prepare them in advance, call ``PortableObservationTracking/prepare()``.
/// A lookup failure triggers an assertion in debug builds. In release builds,
/// `apply` still runs once and the result reports the failure.
///
/// `onChange` runs synchronously on the thread that triggers the event. With
/// both mutation options, a change normally delivers `.willSet` and then
/// `.didSet`. Call `event.cancel()` during `.willSet` to suppress the latter.
/// To observe subsequent changes, start tracking again.
///
/// - Parameters:
///   - options: The notifications to observe. The `.deinit` option requires OS 27.
///   - apply: A synchronous operation that reads the properties to track.
///   - onChange: Receives a borrowed event for each requested notification.
/// - Returns: A result containing the possibly noncopyable value and any tracking
///   error. The observation continues if you discard the result.
@discardableResult
public func withPortableObservationTracking<Result: ~Copyable, Failure: Error>(
    options: PortableObservationTracking.Options,
    _ apply: () throws(Failure) -> Result,
    onChange: @escaping @Sendable (borrowing PortableObservationTracking.Event) -> Void
) throws(Failure) -> PortableObservationTracking.TrackingResult<Result> {
    if #available(anyAppleOS 27.0, *) {
        let value = try Observation.withObservationTracking(options: options.native, apply) { event in
            PortableObservationTracking.Event.deliver(event, to: onChange)
        }
        return .init(value: value)
    }

    guard let mode = ObservationRuntime.Mode(options) else {
        return .init(value: try apply())
    }

    return try trackOnce(apply, onChange: onChange) { notify in
        let runtime = try ObservationRuntime(mode, using: .shared)
        return try runtime.makeTrackingOperation(onChange: notify)
    }
}

func trackOnce<Value: ~Copyable, Failure: Error>(
    _ apply: () throws(Failure) -> Value,
    onChange: @escaping @Sendable (borrowing PortableObservationTracking.Event) -> Void,
    makeTrackingOperation: (@escaping ObservationRuntime.ChangeHandler) throws -> ObservationRuntime.Operation
) throws(Failure) -> PortableObservationTracking.TrackingResult<Value> {
    // The SPI accepts only nonthrowing bodies with copyable results. Keep the
    // actual result on the caller's stack and pass Void through the SPI.
    var result: Swift.Result<Value, Failure>?
    var failedRead: ObservationCancellation?
    let tracking = OneShotTracking()
    tracking.install {
        let track = try makeTrackingOperation(tracking.notify)
        try track {
            switch Swift.Result(catching: apply) {
            case .success(let value):
                result = .success(value)
            case .failure(let error):
                result = .failure(error)
                failedRead = ObservationCancellation()
                failedRead?.recordAccess()
            }
        }
        return failedRead == nil ? onChange : nil
    }

    failedRead?.cancel()
    // A bridge failure can occur on either side of the synchronous read.
    // Only perform an untracked read if the SPI never entered the body.
    if let result = result.take() {
        return .init(value: try result.get(), failure: tracking.failure)
    }
    return .init(value: try apply(), failure: tracking.failure)
}

// Keeping the result must not keep onChange or its captures alive.
@usableFromInline
final class TrackingFailure: Sendable {
    private let first = Mutex<(any Error)?>(nil)

    var error: (any Error)? { first.withLock { $0 } }

    func record(_ error: any Error) {
        first.withLock {
            if $0 == nil { $0 = error }
        }
    }
}

final class OneShotTracking: Sendable {
    typealias Handler = @Sendable (borrowing PortableObservationTracking.Event) -> Void

    let failure = TrackingFailure()
    private let callback = Mutex<Handler?>(nil)

    func install(_ operation: () throws -> Handler?) {
        // A concurrent change can arrive before the bridge returns. Publish
        // the handler only after both the read and registration succeed.
        callback.withLock { handler in
            do {
                handler = try operation()
            } catch {
                failure.record(error)
            }
        }
    }

    func fail(_ error: any Error) {
        failure.record(error)
        _ = callback.withLock { $0.take() }
    }

    func notify(_ change: ObservationRuntime.Change) {
        let handler = callback.withLock { $0 }
        handler?(PortableObservationTracking.Event(change: change, tracking: self))
        if handler == nil || change.isFinal {
            cancel(change)
        }
    }

    func cancel(_ change: ObservationRuntime.Change) {
        do {
            try change.cancel()
        } catch {
            fail(error)
        }
    }
}

// The SPI supplies its handle only to callbacks. This private dependency
// lets us cancel a retired registration or a failed read.
struct ObservationCancellation: Observable, Sendable {
    private let registrar = ObservationRegistrar()

    func recordAccess() {
        registrar.access(self, keyPath: \.self)
    }

    private subscript(_ key: NSObject) -> Void { () }

    static func unenclosed() -> Self? {
        // Nested reads are merged into the enclosing access list. An active
        // list retains the subscript argument. In that case avoid adding a
        // cancellation signal that could invalidate the enclosing observer.
        // Like native tracking, the weak observer detaches on the next write.
        let probe = Self()
        var key = NSObject()
        probe.registrar.access(probe, keyPath: \Self.[key])
        return isKnownUniquelyReferenced(&key) ? Self() : nil
    }

    func cancel() {
        registrar.withMutation(of: self, keyPath: \.self) {}
    }
}
