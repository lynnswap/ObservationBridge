internal import ABIBridge
import Foundation
import Observation
import Synchronization

/// Schedules an initial tracking pass and observes the properties read by each pass.
///
/// The callback runs on its own actor. Changes before the initial pass are visible
/// to that pass. Later changes can coalesce before the actor resumes.
/// See <doc:ContinuousObservation> for event timing and key-path matching.
///
/// - Parameters:
///   - options: The subsequent events to deliver. An empty set requests only
///     the initial pass.
///   - apply: The tracking callback. Read the properties you want to keep
///     observing on every pass, including the initial pass.
/// - Returns: A noncopyable token that keeps the observation alive. On earlier
///   systems, lookup failures trigger an assertion in debug builds. In release
///   builds, preparation and tracking failures stop observation and set `token.error`.
public func withPortableContinuousObservation(
    options: PortableObservationTracking.Options,
    @_inheritActorContext apply: @escaping @isolated(any) @Sendable (borrowing PortableObservationTracking.Event) -> Void
) -> PortableObservationTracking.Token {
    if #available(anyAppleOS 27.0, *) {
        let observation = NativeContinuousObservation()
        // Native tracking is installed synchronously after the callback returns.
        // A dedicated actor gives nonisolated callbacks the same ordering point
        // for sampling, without binding them to the caller's actor.
        let isolation = apply.isolation ?? observation
        let callback = ObservationCallback(apply, trackingIsolation: isolation)
        Task.detached {
            await observation.start(options: options, callback: callback, isolation: isolation)
        }
        let delivery = callback.delivery
        return PortableObservationTracking.Token(delivery: delivery) {
            observation.cancel()
            delivery.cancel()
        }
    }

    let callback = ObservationCallback(apply)
    let slot = ObservationScopeSlot(delivery: callback.delivery)
    Task.detached {
        do {
            let tracking: ObservationRuntime?
            if let mode = ObservationRuntime.Mode(options) {
                tracking = try await ABIRuntime.shared.prepare { try ObservationRuntime(mode, using: $0) }
            } else {
                tracking = nil
            }
            try await slot.run(isolation: apply.isolation, callback: callback, tracking: tracking)
        } catch {
            slot.fail(error)
        }
    }
    return PortableObservationTracking.Token(delivery: callback.delivery) { slot.cancel() }
}

@available(anyAppleOS 27.0, *)
private actor NativeContinuousObservation {
    private struct State: ~Copyable {
        var token: ObservationTracking.Token?
        var cancelled = false
    }

    private nonisolated let state = Mutex(State())

    func start(
        options: PortableObservationTracking.Options,
        callback: ObservationCallback,
        isolation: isolated any Actor
    ) {
        state.withLock { state in
            guard !state.cancelled else { return }
            state.token = withContinuousObservation(options: options.native) { event in
                isolation.assertIsolated()
                PortableObservationTracking.Event.deliver(event, delivery: callback.delivery, to: callback.callAsFunction)
            }
        }
    }

    nonisolated func cancel() {
        state.withLock { state in
            state.cancelled = true
            state.token = nil
        }
    }
}

extension PortableObservationTracking {
    /// A failure starting or running a portable observation.
    public enum Error: Swift.Error, Sendable {
        /// Reading the triggering key path and cancelling its tracking both failed.
        case cancellationFailed(operation: any Swift.Error, cancellation: any Swift.Error)
    }

    /// Prepares the private Observation entry points used on earlier systems.
    ///
    /// Preparation is optional. Call this before the first synchronous read to
    /// move initial lookup off the calling thread. Continuous observation already
    /// performs lookup on a worker. On OS 27 and later, this returns immediately.
    /// Lookup failures trigger an assertion in debug builds and throw in release builds.
    public static func prepare() async throws {
        if #available(anyAppleOS 27.0, *) { return }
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

    func makeTrackingOperation(slot: ObservationScopeSlot) throws -> Operation {
        try makeTrackingOperation { [weak slot] change in
            let keyPath: AnyKeyPath?
            do {
                keyPath = try change.changedKeyPath()
            } catch {
                let failure = change.cancelAfterFailure(error)
                slot?.fail(failure)
                return
            }

            do {
                // A different actor can start the next pass as soon as we resume it.
                if change.isFinal { try change.cancel() }
                slot?.emitChange(kind: change.kind, keyPath: keyPath)
            } catch {
                slot?.fail(error)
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
