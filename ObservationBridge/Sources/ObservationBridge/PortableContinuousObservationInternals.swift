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
        var continuation: CheckedContinuation<Bool, Never>?
    }

    let delivery: ObservationDelivery
    private let state = Mutex(State())

    init(delivery: ObservationDelivery) {
        self.delivery = delivery
    }

    func emitChange(kind: PortableObservationTracking.Event.Kind, keyPath: AnyKeyPath?) {
        let continuation = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            guard !state.cancelled || state.pending != nil else { return nil }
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
        let continuation = state.withLock { state in
            state.cancelled = true
            defer { state.continuation = nil }
            return state.continuation
        }
        delivery.cancel()
        continuation?.resume(returning: false)
    }

    func run(
        isolation: isolated (any Actor)?,
        callback: ObservationCallback,
        tracking: ObservationRuntime?
    ) async throws {
        let track = try tracking?.makeTrackingOperation(slot: self)
        while await withCheckedContinuation({ continuation in
            let (cancelled, pending) = state.withLock { state in
                if !state.cancelled {
                    state.continuation = continuation
                }
                defer { state.pending = nil }
                return (state.cancelled, state.pending)
            }
            if cancelled {
                continuation.resume(returning: false)
                guard pending != nil else { return }
            }

            let apply = {
                callback(PortableObservationTracking.Event(
                    kind: pending?.kind ?? .initial, keyPath: pending?.keyPath, slot: self
                ))
            }
            do {
                if let track, !cancelled {
                    try track(apply)
                } else {
                    apply()
                }
                #if canImport(_ObservationBridgeBenchmarkSupport)
                ObservationBridgeBenchmarkObservationScopeWaiterRegistered()
                #endif
            } catch {
                fail(error)
            }
        }) {}
    }
}
