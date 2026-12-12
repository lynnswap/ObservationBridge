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
///   - options: The subsequent events to deliver. Defaults to
///     ``PortableObservationTracking/Options/didSet``. An empty set requests only
///     the initial pass.
///   - apply: The tracking callback. Read the properties you want to keep
///     observing on every pass, including the initial pass.
///   - currentIsolation: The caller's actor isolation, inferred by default.
/// - Returns: A token that keeps the observation alive until cancellation or
///   release of its last copy. On older systems, runtime preparation and tracking
///   failures stop the observation and set `token.error`.
public func withPortableContinuousObservation(
    options: PortableObservationTracking.Options = .didSet,
    @_inheritActorContext apply: @escaping @isolated(any) @Sendable (borrowing PortableObservationTracking.Event) -> Void,
    _ currentIsolation: isolated (any Actor)? = #isolation
) -> PortableObservationTracking.Token {
    let callback = ObservationCallback(apply)
    if #available(anyAppleOS 27.0, *) {
        let observation = NativeContinuousObservation()
        if let actor = apply.isolation {
            if actor === currentIsolation {
                observation.start(options: options, callback: callback, isolation: currentIsolation)
            } else {
                Task.detached {
                    await observation.start(options: options, callback: callback, isolation: actor)
                }
            }
        } else {
            observation.start(options: options, callback: callback, isolation: nil)
        }
        let delivery = callback.delivery
        return PortableObservationTracking.Token(delivery: delivery) {
            observation.cancel()
            delivery.finish()
        }
    }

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
private final class NativeContinuousObservation: Sendable {
    private struct State: ~Copyable {
        var token: ObservationTracking.Token?
        var cancelled = false
    }

    private let state = Mutex(State())

    func start(
        options: PortableObservationTracking.Options,
        callback: ObservationCallback,
        isolation: isolated (any Actor)?
    ) {
        var native = ObservationTracking.Options()
        if options.contains(.willSet) { native.insert(.willSet) }
        if options.contains(.didSet) { native.insert(.didSet) }
        if options.contains(.deinit) { native.insert(.deinit) }
        state.withLock { state in
            guard !state.cancelled else { return }
            state.token = withContinuousObservation(options: native) { event in
                isolation?.assertIsolated()
                PortableObservationTracking.Event.deliver(event, to: callback)
            }
        }
    }

    func cancel() {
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
    /// Preparation is optional. Each observation resolves the entry points it needs
    /// on a worker. On OS 27 and later, this method returns without any lookup.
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

    func makeTrackingOperation(slot: ObservationScopeSlot) throws -> (() -> Void) throws -> Void {
        let install = NSLock()
        let invoke: (Body) throws -> Void
        switch function {
        case .single(let function, let kind):
            let onChange = try handler(kind, slot: slot, installation: install, cancelAfterChange: true)
            invoke = { try unsafe function.unsafeInvoke($0, onChange) }
        case .combined(let function):
            let willSet = try handler(.willSet, slot: slot, installation: install, cancelAfterChange: false)
            let didSet = try handler(.didSet, slot: slot, installation: install, cancelAfterChange: true)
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

    private func handler(
        _ kind: PortableObservationTracking.Event.Kind,
        slot: ObservationScopeSlot,
        installation: NSLock,
        cancelAfterChange: Bool
    ) throws -> Handler {
        try Handler { [weak slot, changed, cancel] tracking in
            do {
                let keyPath = try installation.withLock {
                    try unsafe changed.unsafeInvoke(on: tracking)
                }
                slot?.emitChange(kind: kind, keyPath: keyPath)
            } catch {
                let operation = error
                do {
                    try unsafe cancel.unsafeInvoke(on: tracking)
                    slot?.fail(operation)
                } catch {
                    slot?.fail(PortableObservationTracking.Error.cancellationFailed(
                        operation: operation, cancellation: error
                    ))
                }
                return
            }
            if cancelAfterChange {
                do {
                    try unsafe cancel.unsafeInvoke(on: tracking)
                } catch {
                    slot?.fail(error)
                }
            }
        }
    }
}
