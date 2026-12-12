import Synchronization

extension PortableObservationTracking {
    /// A token that keeps a portable continuous observation alive.
    ///
    /// Store the token while you need updates. Calling ``cancel()`` consumes
    /// it. The observation also stops when the token goes out of scope.
    /// Tests can attach samplers with ``values(_:)`` to wait for rendered values.
    public struct Token: ~Copyable, Sendable {
        let delivery: ObservationDelivery
        private let cancelOperation: @Sendable () -> Void

        init(delivery: ObservationDelivery, cancel: @escaping @Sendable () -> Void) {
            self.delivery = delivery
            cancelOperation = cancel
        }

        deinit {
            cancelOperation()
        }

        /// The first startup or runtime tracking failure, or nil if none has occurred.
        /// A failure stops the observation. Normal cancellation does not set an error.
        public var error: (any Swift.Error)? {
            delivery.error
        }

        /// Whether the backing observation is still active.
        public var isActive: Bool {
            delivery.isActive
        }

        /// Consumes this token and stops observing new changes.
        ///
        /// Cancelling before the initial pass begins can prevent it from running.
        /// A pending change can still run once.
        public consuming func cancel() {
            _ = consume self
        }

        /// Samples a value after each completed observation delivery.
        ///
        /// If the observation has already delivered at least once, this samples the
        /// current rendered state before returning, unless another callback is
        /// still running. Previously delivered values are not replayed.
        /// Sampling runs asynchronously and can see a later render. Wait for a
        /// sample before making the next change to check intermediate values.
        /// Keep the token alive while recording values. See <doc:TestingObservation>.
        ///
        /// - Parameter sample: The sampler, which inherits the caller's actor
        ///   context and returns a `Sendable` value describing rendered output.
        /// - Returns: A recorder for sampled values. Cancelling the recorder
        ///   detaches its sampler; cancelling the token stops the observation.
        public func values<Value: Sendable>(
            @_inheritActorContext _ sample: @escaping @isolated(any) @Sendable () -> Value
        ) async -> ObservedValues<Value> {
            await delivery.values(sample)
        }

        /// Samples a value on an explicit actor after each completed observation delivery.
        ///
        /// This overload records values with the same timing as ``values(_:)``
        /// and runs the sampler on `actor`. Keep the token alive while recording
        /// values.
        ///
        /// - Parameters:
        ///   - actor: The actor on which to sample rendered output.
        ///   - sample: The sampler, which receives the isolated actor and returns
        ///     a `Sendable` value describing rendered output.
        /// - Returns: A recorder for sampled values. Cancelling the recorder
        ///   detaches its sampler; cancelling the token stops the observation.
        public func values<SampleIsolation: Actor, Value: Sendable>(
            isolation actor: isolated SampleIsolation,
            _ sample: @escaping @Sendable (isolated SampleIsolation) -> Value
        ) async -> ObservedValues<Value> {
            await delivery.values(isolation: actor, sample)
        }
    }
}

final class ObservationDelivery: Sendable {
    private enum Phase {
        case active
        case cancelled
        case finished
    }

    private struct State: Sendable {
        var error: (any Error)?
        var phase = Phase.active
        weak var trackingIsolation: (any Actor)?
        var hasDelivered = false
        var activeDeliveries = 0
        var deliveryGeneration: UInt64 = 0
        var completedDeliveriesAwaitingSampling = 0
        var samplers: [UInt64: SamplerRegistration] = [:]
        var nextSamplerID: UInt64 = 0
    }

    private struct SamplerRegistration: Sendable {
        let sampler: any ObservationDeliverySampler
        var lastSampledGeneration: UInt64
    }

    private struct Registration: Sendable {
        let id: UInt64?
        let sampleImmediately: Bool
        let finishAfterSample: Bool
        let finishDeliveryAfterSample: Bool
    }

    private let state: Mutex<State>

    /// Whether the backing observation is still active.
    public var isActive: Bool {
        state.withLock { state in
            state.phase == .active
        }
    }

    var _isIdleAfterCompletedDeliveryForTesting: Bool {
        state.withLock { state in
            state.hasDelivered
                && state.activeDeliveries == 0
                && state.completedDeliveriesAwaitingSampling == 0
        }
    }

    var error: (any Error)? {
        state.withLock { $0.error }
    }

    func record(error: any Error) {
        state.withLock { state in
            if state.phase == .active && state.error == nil { state.error = error }
        }
    }

    init(trackingIsolation: (any Actor)? = nil) {
        state = Mutex(State(trackingIsolation: trackingIsolation))
    }

    private func sample(_ sampler: any ObservationDeliverySampler) async {
        await sample(sampler, afterTrackingOn: state.withLock { $0.trackingIsolation })
    }

    private func sample(
        _ sampler: any ObservationDeliverySampler,
        afterTrackingOn isolation: isolated (any Actor)?
    ) async {
        // Entering the runner's actor orders both immediate and queued samples
        // after the native registrar has installed the pass's dependencies.
        await sampler.sample()
    }

    /// Samples a value after each completed observation delivery.
    ///
    /// If the observation has already delivered at least once, this samples the
    /// current rendered state before returning. Previously delivered values are
    /// not replayed.
    public func values<Value: Sendable>(
        @_inheritActorContext _ sample: @escaping @isolated(any) @Sendable () -> Value
    ) async -> ObservedValues<Value> {
        let values = ObservedValues<Value>()
        let sampler = ObservationDeliverySamplerBox(sample: sample, values: values)
        return await register(values: values, sampler: sampler)
    }

    /// Samples a value on an explicit actor after each completed observation delivery.
    public func values<SampleIsolation: Actor, Value: Sendable>(
        isolation actor: isolated SampleIsolation,
        _ sample: @escaping @Sendable (isolated SampleIsolation) -> Value
    ) async -> ObservedValues<Value> {
        let values = ObservedValues<Value>()
        let sampler = ObservationDeliveryActorSamplerBox(
            actor: actor,
            sample: sample,
            values: values
        )
        return await register(values: values, sampler: sampler)
    }

    private func register<Value: Sendable>(
        values: ObservedValues<Value>,
        sampler: any ObservationDeliverySampler,
        beforeImmediateSample: (@Sendable () -> Void)? = nil
    ) async -> ObservedValues<Value> {
        let registration = state.withLock { state -> Registration in
            let shouldSampleCurrentDelivery =
                state.hasDelivered
                    && (state.activeDeliveries == 0 || state.completedDeliveriesAwaitingSampling > 0)

            guard state.phase != .finished else {
                return Registration(
                    id: nil,
                    sampleImmediately: shouldSampleCurrentDelivery,
                    finishAfterSample: true,
                    finishDeliveryAfterSample: false
                )
            }

            let id = state.nextSamplerID
            state.nextSamplerID &+= 1
            state.samplers[id] = SamplerRegistration(
                sampler: sampler,
                lastSampledGeneration: state.deliveryGeneration
            )
            if shouldSampleCurrentDelivery {
                state.samplers[id]?.lastSampledGeneration = state.deliveryGeneration
                state.activeDeliveries += 1
                state.completedDeliveriesAwaitingSampling += 1
            }
            return Registration(
                id: id,
                sampleImmediately: shouldSampleCurrentDelivery,
                finishAfterSample: false,
                finishDeliveryAfterSample: shouldSampleCurrentDelivery
            )
        }

        if let id = registration.id {
            values.setCancelOperation { [weak self] in
                self?.removeSampler(id: id)
            }
        }

        if registration.sampleImmediately {
            beforeImmediateSample?()
            await sample(sampler)
            if registration.finishDeliveryAfterSample {
                finishActiveDelivery()
            }
            if registration.finishAfterSample {
                values.finish()
            }
        } else if registration.finishAfterSample {
            values.finish()
        }

        return values
    }

    func _registerValuesForTesting<Value: Sendable>(
        beforeImmediateSample: @escaping @Sendable () -> Void,
        _ sample: @escaping @isolated(any) @Sendable () -> Value
    ) async -> ObservedValues<Value> {
        let values = ObservedValues<Value>()
        let sampler = ObservationDeliverySamplerBox(sample: sample, values: values)
        return await register(
            values: values,
            sampler: sampler,
            beforeImmediateSample: beforeImmediateSample
        )
    }

    func beginDelivery() -> Bool {
        state.withLock { state in
            guard state.phase != .finished else {
                return false
            }

            state.activeDeliveries += 1
            return true
        }
    }

    func endDelivery() -> ObservationDeliveryCompletion {
        let delivery = state.withLock { state -> (isActive: Bool, generation: UInt64, needsSampling: Bool) in
            guard state.activeDeliveries > 0 else {
                return (false, state.deliveryGeneration, false)
            }

            state.hasDelivered = true
            state.deliveryGeneration &+= 1
            let generation = state.deliveryGeneration

            guard !state.samplers.isEmpty || state.completedDeliveriesAwaitingSampling > 0 else {
                state.activeDeliveries -= 1
                return (true, generation, false)
            }

            state.completedDeliveriesAwaitingSampling += 1
            return (true, generation, true)
        }

        if delivery.isActive, !delivery.needsSampling {
            finishSamplersIfInactiveAndIdle()
        }

        return ObservationDeliveryCompletion(
            delivery: self,
            isActive: delivery.isActive,
            generation: delivery.generation,
            needsSampling: delivery.needsSampling
        )
    }

    func cancel() {
        state.withLock { state in
            if state.phase == .active { state.phase = .cancelled }
        }
    }

    func finish() {
        let samplers = state.withLock { state in
            state.phase = .finished
            return takeSamplersIfFinished(&state)
        }
        finish(samplers)
    }

    private func removeSampler(id: UInt64) {
        state.withLock { state in
            state.samplers[id] = nil
        }
    }

    fileprivate func sampleActiveDeliveryAndFinish(generation: UInt64) async {
        let samplers = state.withLock { state -> [any ObservationDeliverySampler] in
            guard state.activeDeliveries > 0, state.completedDeliveriesAwaitingSampling > 0 else {
                return []
            }

            var samplers: [any ObservationDeliverySampler] = []
            for id in state.samplers.keys {
                guard let registration = state.samplers[id], registration.lastSampledGeneration < generation else {
                    continue
                }

                state.samplers[id]?.lastSampledGeneration = generation
                samplers.append(registration.sampler)
            }
            return samplers
        }

        for sampler in samplers {
            await sample(sampler)
        }

        finishActiveDelivery()
    }

    fileprivate func finishActiveDelivery() {
        state.withLock { state in
            guard state.activeDeliveries > 0 else {
                return
            }

            if state.completedDeliveriesAwaitingSampling > 0 {
                state.completedDeliveriesAwaitingSampling -= 1
            }
            state.activeDeliveries -= 1
        }

        finishSamplersIfInactiveAndIdle()
    }

    private func finishSamplersIfInactiveAndIdle() {
        finish(
            state.withLock { state in
                takeSamplersIfFinished(&state)
            }
        )
    }

    private func finish(_ samplers: [any ObservationDeliverySampler]) {
        for sampler in samplers {
            sampler.finish()
        }
    }

    private func takeSamplersIfFinished(
        _ state: inout State
    ) -> [any ObservationDeliverySampler] {
        guard state.phase == .finished, state.activeDeliveries == 0 else {
            return []
        }

        let samplers = state.samplers.values.map(\.sampler)
        state.samplers.removeAll(keepingCapacity: true)
        return samplers
    }
}

final class ObservationDeliveryCompletionQueue: Sendable {
    private struct State: Sendable {
        var completions: [ObservationDeliveryCompletion] = []
        var isDraining = false
    }

    private let state = Mutex(State())

    func enqueue(_ completion: ObservationDeliveryCompletion) {
        guard completion.needsSampling else { return }
        let shouldStartDrain = state.withLock { state in
            state.completions.append(completion)
            guard !state.isDraining else {
                return false
            }

            state.isDraining = true
            return true
        }

        if shouldStartDrain {
            Task {
                await drain()
            }
        }
    }

    private func nextCompletion() -> ObservationDeliveryCompletion? {
        state.withLock { state in
            guard !state.completions.isEmpty else {
                state.isDraining = false
                return nil
            }

            return state.completions.removeFirst()
        }
    }

    private func drain() async {
        while let completion = nextCompletion() {
            await completion.sampleAndFinish()
        }
    }
}

struct ObservationDeliveryCompletion: Sendable {
    private let delivery: ObservationDelivery
    private let isActive: Bool
    private let generation: UInt64
    fileprivate let needsSampling: Bool

    fileprivate init(
        delivery: ObservationDelivery,
        isActive: Bool,
        generation: UInt64,
        needsSampling: Bool
    ) {
        self.delivery = delivery
        self.isActive = isActive
        self.generation = generation
        self.needsSampling = needsSampling
    }

    func sampleAndFinish() async {
        guard isActive, needsSampling else {
            return
        }

        await delivery.sampleActiveDeliveryAndFinish(generation: generation)
    }
}

private protocol ObservationDeliverySampler: AnyObject, Sendable {
    func sample() async
    func finish()
}

private final class ObservationDeliverySamplerBox<Value: Sendable>: ObservationDeliverySampler, @unchecked Sendable {
    private let sampleClosure: @isolated(any) @Sendable () -> Value
    private let values: ObservedValues<Value>

    init(
        sample: @escaping @isolated(any) @Sendable () -> Value,
        values: ObservedValues<Value>
    ) {
        self.sampleClosure = sample
        self.values = values
    }

    func sample() async {
        guard values.beginDelivery() else {
            return
        }
        defer {
            values.endDelivery()
        }

        let value = await sampleClosure()
        values.record(value)
    }

    func finish() {
        values.finish()
    }
}

private final class ObservationDeliveryActorSamplerBox<SampleIsolation: Actor, Value: Sendable>: ObservationDeliverySampler, @unchecked Sendable {
    private let actor: SampleIsolation
    private let sampleClosure: @Sendable (isolated SampleIsolation) -> Value
    private let values: ObservedValues<Value>

    init(
        actor: isolated SampleIsolation,
        sample: @escaping @Sendable (isolated SampleIsolation) -> Value,
        values: ObservedValues<Value>
    ) {
        self.actor = actor
        self.sampleClosure = sample
        self.values = values
    }

    func sample() async {
        guard values.beginDelivery() else {
            return
        }
        defer {
            values.endDelivery()
        }

        let value = await sampleClosure(actor)
        values.record(value)
    }

    func finish() {
        values.finish()
    }
}
