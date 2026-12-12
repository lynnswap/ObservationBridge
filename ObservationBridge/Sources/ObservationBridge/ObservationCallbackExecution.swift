import Observation

struct ObservationCallback: Sendable {
    let apply: @isolated(any) @Sendable (borrowing PortableObservationTracking.Event) -> Void
    let delivery = ObservationDelivery()
    private let completions = ObservationDeliveryCompletionQueue()

    init(_ apply: @escaping @isolated(any) @Sendable (borrowing PortableObservationTracking.Event) -> Void) {
        self.apply = apply
    }

    // Both runners enter apply.isolation before starting a synchronous tracking pass.
    @diagnose(ConversionFromIsolatedAnyToSynchronous, as: ignored, reason: "swiftlang/swift#89361")
    func callAsFunction(_ event: borrowing PortableObservationTracking.Event) {
        apply.isolation?.assertIsolated()
        let body = apply as @Sendable (borrowing PortableObservationTracking.Event) -> Void
        // A change that woke the runner before cancellation still gets its last pass.
        let sampling = delivery.beginDelivery()
        body(event)
        if sampling {
            completions.enqueue(delivery.endDelivery())
        }
    }
}
