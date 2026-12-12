import Observation

final class ObservationCallback: Sendable {
    let apply: @isolated(any) @Sendable (borrowing PortableObservationTracking.Event) -> Void
    let delivery: ObservationDelivery
    private let completions = ObservationDeliveryCompletionQueue()

    init(
        _ apply: @escaping @isolated(any) @Sendable (borrowing PortableObservationTracking.Event) -> Void,
        trackingIsolation: (any Actor)? = nil
    ) {
        self.apply = apply
        delivery = ObservationDelivery(trackingIsolation: trackingIsolation)
    }

    deinit {
        // Only the runner knows whether a change woke it before cancellation.
        // Its last reference to the callback covers that final tracking pass.
        delivery.finish()
    }

    func callAsFunction(_ event: borrowing PortableObservationTracking.Event) {
        self(event, tracking: { $0() })
    }

    // Both runners enter apply.isolation before starting a synchronous tracking pass.
    @diagnose(ConversionFromIsolatedAnyToSynchronous, as: ignored, reason: "swiftlang/swift#89361")
    func callAsFunction(
        _ event: borrowing PortableObservationTracking.Event,
        tracking: (() -> Void) throws -> Void
    ) rethrows {
        apply.isolation?.assertIsolated()
        let body = apply as @Sendable (borrowing PortableObservationTracking.Event) -> Void
        var delivered = false
        func run() {
            guard delivery.beginDelivery() else { return }
            body(event)
            delivered = true
        }

        // The backport installs its observers after run returns. A sampler
        // can wake the next writer on another actor.
        defer {
            if delivered { completions.enqueue(delivery.endDelivery()) }
        }
        try tracking(run)
    }
}
