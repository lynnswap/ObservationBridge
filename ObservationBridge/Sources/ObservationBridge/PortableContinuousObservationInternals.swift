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

    // Each set of reads has its own identity. A registrar can still be
    // returning a change after those reads have been replaced.
    final class Registration: Sendable {
        let cancel: @Sendable () -> Void

        init(cancel: @escaping @Sendable () -> Void) {
            self.cancel = cancel
        }
    }

    private struct State: Sendable {
        var cancelled = false
        var pending: PendingEvent?
        var continuation: CheckedContinuation<Bool, Never>?
        var current: Registration?
        var willSetReads: Registration?

        func contains(_ registration: Registration) -> Bool {
            current === registration || willSetReads === registration
        }

        mutating func takeRegistrations() -> (Registration?, Registration?) {
            (current.take(), willSetReads.take())
        }
    }

    let delivery: ObservationDelivery
    private let state = Mutex(State())

    init(delivery: ObservationDelivery) {
        self.delivery = delivery
    }

    func isCurrent(_ registration: Registration) -> Bool {
        state.withLock { $0.contains(registration) }
    }

    func emitChange(kind: PortableObservationTracking.Event.Kind, keyPath: AnyKeyPath?, registration: Registration) {
        let continuation = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            guard state.contains(registration) else { return nil }
            if #available(anyAppleOS 27.0, *), kind == .deinit,
               let latest = state.willSetReads, registration !== latest { return nil }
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
        let (continuation, retired) = state.withLock { state in
            state.cancelled = true
            return (state.continuation.take(), state.takeRegistrations())
        }
        delivery.cancel()
        retired.0?.cancel()
        retired.1?.cancel()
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
            if options.contains([.willSet, .didSet]), let pending = takeWillSet() {
                let event = PortableObservationTracking.Event(kind: pending.kind, keyPath: pending.keyPath, slot: self)
                try track(event, callback: callback, options: options, runtime: runtime, intermediate: true)
                continue
            }
            if #available(anyAppleOS 27.0, *), delivery.isActive {
                startNative(isolation: isolation, callback: callback, options: options)
                return
            }
            try deliver(callback, options: options, runtime: runtime)
        }
    }

    private func takeWillSet() -> PendingEvent? {
        state.withLock { state in
            guard let pending = state.pending, pending.kind == .willSet else { return nil }
            state.pending = nil
            return pending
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
                        let retire = state.takeRegistrations()
                        if !state.cancelled { state.current = Registration(cancel: native.cancel) }
                        return (state.pending.take(), state.cancelled, retire)
                    }
                    retire.0?.cancel()
                    retire.1?.cancel()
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
        let (pending, cancelled, retire) = state.withLock { state in
            (state.pending.take(), state.cancelled, state.takeRegistrations())
        }
        retire.0?.cancel()
        retire.1?.cancel()
        guard !cancelled || pending != nil else { return }
        let event = PortableObservationTracking.Event(
            kind: pending?.kind ?? .initial, keyPath: pending?.keyPath, slot: self
        )
        try track(event, callback: callback, options: options, runtime: runtime, intermediate: false)
    }

    private func track(
        _ event: borrowing PortableObservationTracking.Event,
        callback: ObservationCallback,
        options: PortableObservationTracking.Options,
        runtime: ObservationRuntime?,
        intermediate: Bool
    ) throws {
        // Signalling during setup could overwrite a concurrent writer's
        // changed key path. Signal only after retiring this registration.
        let signal = runtime == nil ? nil : ObservationCancellation.unenclosed()
        let registration = Registration { signal?.cancel() }
        let (active, previous) = state.withLock { state -> (Bool, Registration?) in
            guard !state.cancelled else { return (false, nil) }
            if intermediate {
                defer { state.willSetReads = registration }
                return (true, state.willSetReads)
            }
            state.current = registration
            return (true, nil)
        }
        previous?.cancel()
        guard active else {
            callback(event)
            return
        }
        let track = try runtime?.makeTrackingOperation(slot: self, registration: registration)
        try callback(event, tracking: { read in
            func register() {
                if #available(anyAppleOS 27.0, *), options.contains(.deinit) {
                    // Only mutation events have a tracking handle. Keep their
                    // registration separate so it can release surviving keys.
                    Observation.withObservationTracking(options: .deinit, read) { [weak self, weak registration] _ in
                        if let registration {
                            self?.emitChange(kind: .deinit, keyPath: nil, registration: registration)
                        }
                    }
                } else {
                    read()
                }
            }
            if let track {
                try track {
                    register()
                    signal?.recordAccess()
                }
                // The client can cancel from inside the callback, before the
                // registrar has installed the reads.
                if !isCurrent(registration) { registration.cancel() }
            } else {
                register()
            }
        })
        #if canImport(_ObservationBridgeBenchmarkSupport)
        ObservationBridgeBenchmarkObservationScopeWaiterRegistered()
        #endif
    }
}
