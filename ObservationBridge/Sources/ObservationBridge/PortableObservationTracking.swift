import Observation
import Synchronization

/// Tracks the observable properties read by `apply` and returns its result.
///
/// This function runs `apply` synchronously. If it throws, the same error is
/// propagated and `onChange` won't run. An empty option set requests no events.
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
/// - Returns: The value returned by `apply`, which can be noncopyable.
public func withPortableObservationTracking<Result: ~Copyable, Failure: Error>(
    options: PortableObservationTracking.Options,
    _ apply: () throws(Failure) -> Result,
    onChange: @escaping @Sendable (borrowing PortableObservationTracking.Event) -> Void
) throws(Failure) -> Result {
    if #available(anyAppleOS 27.0, *) {
        return try Observation.withObservationTracking(options: options.native, apply) { event in
            PortableObservationTracking.Event.deliver(event, to: onChange)
        }
    }

    guard let mode = ObservationRuntime.Mode(options) else {
        return try apply()
    }

    // The SPI accepts only nonthrowing bodies with copyable results. Keep the
    // actual result on the caller's stack and pass Void through the SPI.
    var result: Swift.Result<Result, Failure>?
    var failedRead: FailedRead?

    typealias Handler = @Sendable (borrowing PortableObservationTracking.Event) -> Void
    let callback = Mutex<Handler?>(nil)
    @Sendable func notify(_ tracking: ObservationTracking, kind: PortableObservationTracking.Event.Kind) {
        let handler = callback.withLock { $0 }
        handler?(PortableObservationTracking.Event(kind: kind, tracking: tracking))
        if handler == nil || kind == .didSet || mode != .both {
            tracking.cancelPortableTracking()
        }
    }

    // A registrar may notify a different thread before it has saved the IDs
    // needed by cancel(). Publish the callback only after successful setup.
    callback.withLock { handler in
        func run() {
            switch Swift.Result(catching: apply) {
            case .success(let value):
                result = .success(value)
                handler = onChange
            case .failure(let error):
                result = .failure(error)
                failedRead = FailedRead()
            }
        }

        switch mode {
        case .willSet:
            trackObservation(run, willSet: { notify($0, kind: .willSet) })
        case .didSet:
            trackObservation(run, didSet: { notify($0, kind: .didSet) })
        case .both:
            trackObservation(
                run,
                willSet: { notify($0, kind: .willSet) },
                didSet: { notify($0, kind: .didSet) }
            )
        }
    }

    failedRead?.cancel()
    // All three SPI overloads run their body exactly once before returning.
    return try result.take()!.get()
}

// The SPI always installs observers, even when apply throws. Only its callback
// receives the tracking handle. Record a private access on failure so we can
// trigger that callback and cancel every registration before rethrowing.
private struct FailedRead: Observable {
    private let registrar = ObservationRegistrar()

    init() {
        registrar.access(self, keyPath: \.self)
    }

    func cancel() {
        registrar.withMutation(of: self, keyPath: \.self) {}
    }
}

// SwiftUI SPI exported by libswiftObservation. Keep the generic result and
// ObservationTracking receiver conventions of the original declarations.
@_silgen_name("$s11Observation04withA8Tracking_7willSetxxyXE_yAA0aC0VYbctlF")
private func trackObservation<T>(
    _ apply: () -> T,
    willSet: @escaping @Sendable (ObservationTracking) -> Void
) -> T

@_silgen_name("$s11Observation04withA8Tracking_6didSetxxyXE_yAA0aC0VYbctlF")
private func trackObservation<T>(
    _ apply: () -> T,
    didSet: @escaping @Sendable (ObservationTracking) -> Void
) -> T

@_silgen_name("$s11Observation04withA8Tracking_7willSet03didE0xxyXE_yAA0aC0VYbcyAFYbctlF")
private func trackObservation<T>(
    _ apply: () -> T,
    willSet: @escaping @Sendable (ObservationTracking) -> Void,
    didSet: @escaping @Sendable (ObservationTracking) -> Void
) -> T

extension ObservationTracking {
    @_silgen_name("$s11Observation0A8TrackingV7changeds10AnyKeyPathCSgvg")
    func portableChangedKeyPath() -> AnyKeyPath?

    @_silgen_name("$s11Observation0A8TrackingV6cancelyyF")
    func cancelPortableTracking()
}
