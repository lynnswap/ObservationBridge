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

    func fail(_ error: any Error) {
        delivery.record(error: error)
        cancel()
        delivery.finish()
    }

    func cancel() {
        let (continuation, cancelCurrent) = state.withLock { state in
            state.cancelled = true
            return (state.continuation.take(), state.cancelCurrent.take())
        }
        delivery.cancel()
        cancelCurrent?()
        continuation?.resume(returning: false)
    }

    func run(
        isolation: isolated (any Actor)?,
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
            if options.contains([.willSet, .didSet]), let pending = takeWillSet() {
                callback(PortableObservationTracking.Event(
                    kind: pending.kind, keyPath: pending.keyPath, slot: self
                ))
                continue
            }
            if #available(anyAppleOS 27.0, *), let isolation, delivery.isActive {
                await startNative(isolation: isolation, callback: callback, options: options)
                return
            }
            try deliver(callback, options: options, runtime: runtime)
        }
    }

    private func takeWillSet() -> PendingEvent? {
        state.withLock { state in
            guard state.pending?.kind == .willSet else { return nil }
            return state.pending.take()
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
                        let retire = state.cancelCurrent.take()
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
            return (state.pending.take(), state.cancelled, state.generation, state.cancelCurrent.take())
        }
        retire?()
        guard !cancelled || pending != nil else { return }
        let event = PortableObservationTracking.Event(
            kind: pending?.kind ?? .initial, keyPath: pending?.keyPath, slot: self
        )
        if cancelled {
            callback(event)
        } else {
            let track = try runtime?.makeTrackingOperation(slot: self, generation: generation)
            try callback(event, tracking: { read in
                if #available(anyAppleOS 27.0, *), options.contains(.deinit) {
                    // A deinit can leave mutation observers installed on other
                    // objects. Track a private access in both registrations so
                    // the next pass can retire them together.
                    let cancellation = track.map { _ in ObservationCancellation() }
                    try Observation.withObservationTracking(options: options.native) {
                        if let track {
                            try track {
                                cancellation?.recordAccess()
                                read()
                            }
                        } else {
                            read()
                        }
                    } onChange: { [weak self] event in
                        if event.kind == .deinit {
                            self?.emitChange(kind: .deinit, keyPath: nil, generation: generation)
                        }
                    }
                    if let cancellation {
                        let cancelled = state.withLock { state in
                            if !state.cancelled { state.cancelCurrent = cancellation.cancel }
                            return state.cancelled
                        }
                        if cancelled { cancellation.cancel() }
                    }
                } else if let track {
                    try track(read)
                } else {
                    read()
                }
            })
        }
        #if canImport(_ObservationBridgeBenchmarkSupport)
        ObservationBridgeBenchmarkObservationScopeWaiterRegistered()
        #endif
    }
}
