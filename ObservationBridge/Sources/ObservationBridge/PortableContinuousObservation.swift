internal import ABIBridge
import Foundation
import Observation
import Synchronization

/// Tracks the properties read by each callback and observes subsequent changes.
///
/// The first pass runs before this function returns when the callback can run
/// in the caller's isolation. A callback explicitly isolated to a different
/// actor starts asynchronously on that actor. Later changes can coalesce.
/// See <doc:ContinuousObservation> for event timing and key-path matching.
///
/// - Parameters:
///   - options: Notifications to observe. Defaults to `.didSet`. An empty set
///     requests only the initial pass.
///   - apply: Read the properties to track on every pass, including the first.
///   - currentIsolation: The caller's actor, inferred by default.
/// - Returns: A token that keeps the observation alive. Mutation tracking
///   resolves private APIs synchronously. Lookup failures trigger an assertion
///   in debug builds and set `token.error` in release builds.
public func withPortableContinuousObservation(
    options: PortableObservationTracking.Options = .didSet,
    @_inheritActorContext apply: @escaping @isolated(any) @Sendable (borrowing PortableObservationTracking.Event) -> Void,
    _ currentIsolation: isolated (any Actor)? = #isolation
) -> PortableObservationTracking.Token {
    // A nonisolated callback can start inline without retaining the caller's
    // actor in the task that waits for future changes.
    let isolation = apply.isolation ?? ObservationExecutor()
    let callback = ObservationCallback(apply, trackingIsolation: isolation)
    let slot = ObservationScopeSlot(delivery: callback.delivery)
    let token = PortableObservationTracking.Token(delivery: callback.delivery) { slot.cancel() }
    do {
        let runtime = try ObservationRuntime.Mode(options).map { try ObservationRuntime($0, using: .shared) }
        let startsInline = apply.isolation == nil || ObjectIdentifier(isolation) == currentIsolation.map(ObjectIdentifier.init)
        if startsInline {
            try slot.deliver(callback, options: options, runtime: runtime)
        }
        if slot.delivery.isActive {
            Task.detached {
                do {
                    try await slot.run(
                        isolation: isolation, callback: callback, options: options,
                        runtime: runtime, started: startsInline
                    )
                } catch {
                    slot.fail(error)
                }
            }
        }
    } catch {
        slot.fail(error)
    }
    return token
}

// Native observation installs its reads after apply returns. Serialize sampling
// with that installation even when the client has no actor of its own.
private actor ObservationExecutor {}

extension PortableObservationTracking {
    /// A failure starting or running a portable observation.
    public enum Error: Swift.Error, Sendable {
        /// Reading the triggering key path and cancelling its tracking both failed.
        case cancellationFailed(operation: any Swift.Error, cancellation: any Swift.Error)
    }

    /// Prepares the private Observation entry points used for mutation tracking.
    ///
    /// Preparation is optional. Call this before the first synchronous read to
    /// move initial lookup off the calling thread. Continuous observation uses
    /// these entry points on every OS.
    /// Lookup failures trigger an assertion in debug builds and throw in release builds.
    public static func prepare() async throws {
        try await ABIRuntime.shared.prepare { runtime in
            for mode in ObservationRuntime.Mode.allCases {
                _ = try ObservationRuntime(mode, using: runtime)
            }
        }
    }
}

struct ObservationRuntime: Sendable {
    enum Mode: CaseIterable, Sendable {
        case willSet, didSet, both

        init?(_ options: PortableObservationTracking.Options) {
            switch (options.contains(.willSet), options.contains(.didSet)) {
            case (true, true): self = .both
            case (true, false): self = .willSet
            case (false, true): self = .didSet
            case (false, false): return nil
            }
        }
    }

    private typealias Body = NativeSwiftClosure<() -> Void>
    private typealias Handler = NativeSwiftClosure<@Sendable (NativeSwiftBorrowedValue) -> Void>
    private typealias Single = (Body, Handler) -> Void
    private typealias Combined = (Body, Handler, Handler) -> Void

    private enum Function: Sendable {
        case single(NativeSwiftFunction<Single>, PortableObservationTracking.Event.Kind)
        case combined(NativeSwiftFunction<Combined>)
    }

    private let function: Function
    private let changed: NativeSwiftMethod<() -> AnyKeyPath?>
    private let cancel: NativeSwiftMethod<() -> Void>

    init(_ mode: Mode, using runtime: ABIRuntime) throws {
        do {
            try self.init(resolving: mode, using: runtime)
        } catch {
            assertionFailure("Failed to resolve Observation SPI for \(mode): \(error)")
            throw error
        }
    }

    private init(resolving mode: Mode, using runtime: ABIRuntime) throws {
        let type = try runtime.resolveAndWait(.swift(.type("Observation.ObservationTracking")))
        changed = try type.resolveAndWait(.swift(.getter(
            "changed", as: (() -> AnyKeyPath?).self, receiverABI: .opaque(named: type.name)
        )))
        cancel = try type.resolveAndWait(.swift(.method(
            "cancel()", as: (() -> Void).self, receiverABI: .opaque(named: type.name)
        )))

        let handler = "@Sendable (Observation.ObservationTracking) -> ()"
        func resolve<Signature>(_ parameters: String, as signature: Signature.Type) throws -> NativeSwiftFunction<Signature> {
            try runtime.resolveAndWait(
                .swift(.function(
                    "Observation.withObservationTracking<A>(_: () -> A, \(parameters)) -> A",
                    as: signature,
                    genericArguments: [.type(Void.self)],
                    valueABIs: [type: .opaque(named: type.name)]
                )),
                in: .image(type.image),
                loading: .loadedOnly
            )
        }
        switch mode {
        case .willSet:
            function = .single(try resolve("willSet: \(handler)", as: Single.self), .willSet)
        case .didSet:
            function = .single(try resolve("didSet: \(handler)", as: Single.self), .didSet)
        case .both:
            function = .combined(try resolve("willSet: \(handler), didSet: \(handler)", as: Combined.self))
        }
    }

    /// Valid only for the duration of the synchronous native callback.
    struct Change {
        let kind: PortableObservationTracking.Event.Kind
        let isFinal: Bool
        fileprivate let runtime: ObservationRuntime
        fileprivate let tracking: NativeSwiftBorrowedValue

        func changedKeyPath() throws -> AnyKeyPath? {
            try unsafe runtime.changed.unsafeInvoke(on: tracking)
        }

        func cancel() throws {
            try unsafe runtime.cancel.unsafeInvoke(on: tracking)
        }

        func cancelAfterFailure(_ operation: any Error) -> any Error {
            do {
                try cancel()
                return operation
            } catch {
                return PortableObservationTracking.Error.cancellationFailed(
                    operation: operation, cancellation: error
                )
            }
        }
    }

    typealias Operation = (() -> Void) throws -> Void
    typealias ChangeHandler = @Sendable (Change) -> Void

    @TaskLocal private static var acquiringHandle = false

    func makeTrackingOperation(slot: ObservationScopeSlot, generation: UInt64) throws -> Operation {
        let register = try makeTrackingOperation { [weak slot] change in
            let keyPath: AnyKeyPath?
            do {
                // The SPI shares its last changed key path across writers.
                // Only the synchronous call that requests the handle is internal.
                if Self.acquiringHandle {
                    let handle = try change.tracking.copy().take(as: ObservationTracking.self)
                    slot?.installCancellation(for: generation) { [weak slot, cancel] in
                        do {
                            try unsafe cancel.unsafeInvoke(on: handle)
                        } catch {
                            slot?.fail(error)
                        }
                    }
                    return
                }
                keyPath = try change.changedKeyPath()
            } catch {
                let failure = change.cancelAfterFailure(error)
                slot?.fail(failure)
                return
            }

            do {
                // A different actor can start the next pass as soon as we resume it.
                if change.isFinal { try change.cancel() }
                slot?.emitChange(kind: change.kind, keyPath: keyPath, generation: generation)
            } catch {
                slot?.fail(error)
            }
        }

        return { read in
            let signal = ObservationCancellation()
            try register {
                read()
                signal.recordAccess()
            }
            // Signal before any enclosing tracking scope installs its reads.
            // Later cancellation must never mutate a dependency of that scope.
            Self.$acquiringHandle.withValue(true) {
                if case .single(_, .willSet) = function {
                    signal.willSet()
                } else {
                    signal.didSet()
                }
            }
        }
    }

    func makeTrackingOperation(onChange: @escaping ChangeHandler) throws -> Operation {
        let install = NSLock()
        func handler(_ kind: PortableObservationTracking.Event.Kind, isFinal: Bool) throws -> Handler {
            try Handler { tracking in
                // Wait for installation to finish, then release the lock before
                // calling user code, which may trigger another mutation.
                install.withLock {}
                onChange(Change(kind: kind, isFinal: isFinal, runtime: self, tracking: tracking))
            }
        }

        let invoke: (Body) throws -> Void
        switch function {
        case .single(let function, let kind):
            let notify = try handler(kind, isFinal: true)
            invoke = { try unsafe function.unsafeInvoke($0, notify) }
        case .combined(let function):
            let willSet = try handler(.willSet, isFinal: false)
            let didSet = try handler(.didSet, isFinal: true)
            invoke = { try unsafe function.unsafeInvoke($0, willSet, didSet) }
        }
        return { apply in
            // The registrar can notify another thread before _installTracking saves
            // its observer IDs. Cancelling then would leave those observers installed.
            var installing = false
            defer {
                if installing { install.unlock() }
            }
            try unsafe Body.withUnsafeNonescaping({
                apply()
                install.lock()
                installing = true
            }, invoke)
        }
    }
}
