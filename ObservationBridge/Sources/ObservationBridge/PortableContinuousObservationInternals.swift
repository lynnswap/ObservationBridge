import Observation
import Synchronization

#if canImport(_ObservationBridgeBenchmarkSupport)
internal import _ObservationBridgeBenchmarkSupport
#endif

/// The registrar can replace the pending event until the callback's actor resumes.
final class ObservationScopeSlot: Sendable {
    // The key path is only used for equality, never applied to a value across actors.
    private struct PendingEvent: @unchecked Sendable {
        let kind: PortableObservationTracking.Event.Kind
        let keyPath: AnyKeyPath?
    }

    private struct State: Sendable {
        var cancelled = false
        var pending: PendingEvent?
        var generation: UInt64 = 0
        var continuation: CheckedContinuation<Bool, Never>?
        var cancelCurrent: (@Sendable () -> Void)?
        var cancelWillSetReads: (@Sendable () -> Void)?

        mutating func takeCancellation() -> (@Sendable () -> Void)? {
            let first = cancelCurrent.take()
            guard let additional = cancelWillSetReads.take() else { return first }
            return {
                first?()
                additional()
            }
        }
    }

    let delivery: ObservationDelivery
    private let state = Mutex(State())

    init(delivery: ObservationDelivery) {
        self.delivery = delivery
    }

    func emitChange(kind: PortableObservationTracking.Event.Kind, keyPath: AnyKeyPath?, generation: UInt64) {
        let continuation = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            // Two writers can both enter the same registrar callback before
            // either cancels it. Once we consume a pass, a late notification
            // must not start another registration for those same reads.
            guard state.generation == generation else { return nil }
            guard !state.cancelled else { return nil }
            // A writer can still be returning from willSet after another
            // writer has completed the registration. Preserve that final event.
            if let pending = state.pending, pending.kind != .willSet { return nil }
            state.pending = PendingEvent(kind: kind, keyPath: keyPath)
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(returning: true)
    }

    func installCancellation(for generation: UInt64, cancel: @escaping @Sendable () -> Void) {
        let retire = state.withLock { state -> (@Sendable () -> Void)? in
            guard !state.cancelled, generation == state.generation else { return cancel }
            if state.cancelCurrent == nil {
                state.cancelCurrent = cancel
                return nil
            }
            defer { state.cancelWillSetReads = cancel }
            return state.cancelWillSetReads
        }
        retire?()
    }

    func fail(_ error: any Error) {
        delivery.record(error: error)
        cancel()
        delivery.finish()
    }

    func cancel() {
        let (continuation, cancelCurrent) = state.withLock { state in
            state.cancelled = true
            return (state.continuation.take(), state.takeCancellation())
        }
        delivery.cancel()
        cancelCurrent?()
        continuation?.resume(returning: false)
    }

    func run(
        isolation: isolated any Actor,
        callback: ObservationCallback,
        options: PortableObservationTracking.Options,
        runtime: ObservationRuntime?,
        started: Bool
    ) async throws {
        if !started, delivery.isActive {
            try deliver(callback, options: options, runtime: runtime)
        }
        while await waitForChange() {
            // With both notifications the original registration is still
            // listening for didSet. Keep it until the write has completed,
            // including when the writer finishes during this callback.
            if options.contains([.willSet, .didSet]), let (pending, generation) = takeWillSet() {
                let event = PortableObservationTracking.Event(kind: pending.kind, keyPath: pending.keyPath, slot: self)
                try track(event, callback: callback, options: options, runtime: runtime, generation: generation)
                continue
            }
            if #available(anyAppleOS 27.0, *), delivery.isActive {
                startNative(isolation: isolation, callback: callback, options: options)
                return
            }
            try deliver(callback, options: options, runtime: runtime)
        }
    }

    private func takeWillSet() -> (PendingEvent, UInt64)? {
        state.withLock { state in
            guard let pending = state.pending, pending.kind == .willSet else { return nil }
            state.pending = nil
            return (pending, state.generation)
        }
    }

    @available(anyAppleOS 27.0, *)
    private final class NativeObservation: Sendable {
        let token = Mutex<ObservationTracking.Token?>(nil)

        func cancel() { token.withLock { $0 = nil } }
    }

    @available(anyAppleOS 27.0, *)
    private func startNative(
        isolation: isolated any Actor,
        callback: ObservationCallback,
        options: PortableObservationTracking.Options
    ) {
        // Swift schedules its initial pass on this actor. Use it to deliver
        // the first pending mutation and collect the next set of dependencies
        // in one pass. Later changes stay entirely in native observation.
        let native = NativeObservation()
        native.token.withLock { token in
            token = withContinuousObservation(options: options.native) { [self] event in
                isolation.assertIsolated()
                if event.kind == .initial {
                    let (pending, cancelled, retire) = state.withLock { state in
                        state.generation &+= 1
                        let retire = state.takeCancellation()
                        if !state.cancelled { state.cancelCurrent = native.cancel }
                        return (state.pending.take(), state.cancelled, retire)
                    }
                    retire?()
                    if cancelled { event.cancel() }
                    if let pending {
                        callback(PortableObservationTracking.Event(
                            kind: pending.kind, keyPath: pending.keyPath, slot: self
                        ))
                    }
                } else {
                    PortableObservationTracking.Event.deliver(event, slot: self, to: callback.callAsFunction)
                }
            }
        }
    }

    private func waitForChange() async -> Bool {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Bool? in
                // The first write can precede the start of this task.
                if state.pending != nil { return true }
                if state.cancelled { return false }
                state.continuation = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    func deliver(
        _ callback: ObservationCallback,
        options: PortableObservationTracking.Options,
        runtime: ObservationRuntime?
    ) throws {
        let (pending, cancelled, generation, retire) = state.withLock { state in
            state.generation &+= 1
            return (state.pending.take(), state.cancelled, state.generation, state.takeCancellation())
        }
        retire?()
        guard !cancelled || pending != nil else { return }
        let event = PortableObservationTracking.Event(
            kind: pending?.kind ?? .initial, keyPath: pending?.keyPath, slot: self
        )
        try track(event, callback: callback, options: options, runtime: runtime, generation: generation)
    }

    private func track(
        _ event: borrowing PortableObservationTracking.Event,
        callback: ObservationCallback,
        options: PortableObservationTracking.Options,
        runtime: ObservationRuntime?,
        generation: UInt64
    ) throws {
        if !delivery.isActive {
            callback(event)
        } else {
            let track = try runtime?.makeTrackingOperation(slot: self, generation: generation)
            try callback(event, tracking: { read in
                func register() {
                    if #available(anyAppleOS 27.0, *), options.contains(.deinit) {
                        // A deinit event has no tracking handle. Leave mutations
                        // to the cancellable SPI registration so surviving
                        // objects don't retain their earlier key paths.
                        Observation.withObservationTracking(options: .deinit, read) { [weak self] _ in
                            self?.emitChange(kind: .deinit, keyPath: nil, generation: generation)
                        }
                    } else {
                        read()
                    }
                }
                if let track { try track(register) } else { register() }
            })
        }
        #if canImport(_ObservationBridgeBenchmarkSupport)
        ObservationBridgeBenchmarkObservationScopeWaiterRegistered()
        #endif
    }
}
