import Darwin
import ObjectiveC
import Observation
import Synchronization
import Testing
@testable import ObservationBridge

private struct ScopePass: Sendable, Equatable {
    let kind: PortableObservationTracking.Event.Kind
    let value: Int
    let isEnabled: Bool
}

private final class WeakDeinitProbeModelBox: @unchecked Sendable {
    weak var model: DeinitProbeCounterModel?
}

@Suite(.serialized)
final class ObservationScopeObserveTests {
    @Test
    func classEnumerationCanRealizeObservationTypes() {
        // XCTest discovers subclasses this way before any test runs.
        unsafe free(UnsafeMutableRawPointer(objc_copyClassList(nil)))
    }

    @MainActor
    @Test(arguments: [PortableObservationTracking.Options.didSet, .willSet])
    func mutationObservationStartsWithoutPreparation(
        options: PortableObservationTracking.Options
    ) async {
        let model = MainActorCounterModel()
        let rendered = RenderedValue(ScopePass(kind: .initial, value: -1, isEnabled: false))
        let changeKind: PortableObservationTracking.Event.Kind = options == .willSet ? .willSet : .didSet
        let token = withPortableContinuousObservation(options: options) { event in
            MainActor.assertIsolated()
            rendered.set(ScopePass(kind: event.kind, value: model.value, isEnabled: false))
        }
        #expect(token.isActive == true)
        #expect(token.error == nil)
        let values = await token.values { rendered.value }
        var cursor = ObservedValuesCursor(values)
        #expect(await cursor.next() == ScopePass(kind: .initial, value: 0, isEnabled: false))
        model.value = 1
        #expect(await cursor.next() == ScopePass(kind: changeKind, value: 1, isEnabled: false))
        model.value = 2
        #expect(await cursor.next() == ScopePass(kind: changeKind, value: 2, isEnabled: false))
        #expect(token.isActive == true)
        #expect(token.error == nil)
        token.cancel()
        #expect(await waitUntilCondition { !values.isActive })
        model.value = 3
        #expect(rendered.value == ScopePass(kind: changeKind, value: 2, isEnabled: false))
    }

    @Test
    func prepareSucceedsOnSupportedSystems() async throws {
        try await PortableObservationTracking.prepare()
    }

    @Test
    func trackingFailureStopsObservationAndSamplers() async {
        enum Failure: Error { case first, second }
        let delivery = ObservationDelivery()
        let slot = ObservationScopeSlot(delivery: delivery)
        let token = PortableObservationTracking.Token(delivery: delivery) { slot.cancel() }
        let values = await token.values { true }
        slot.fail(Failure.first)
        slot.fail(Failure.second)
        #expect(token.isActive == false)
        #expect(!values.isActive)
        #expect(token.error as? Failure == .first)
    }

    @Test
    func observationEventKindStaticValuesAreEquatable() {
        #expect(PortableObservationTracking.Event.Kind.initial == .initial)
        #expect(PortableObservationTracking.Event.Kind.didSet == .didSet)
        #expect(PortableObservationTracking.Event.Kind.initial != .didSet)
        #expect(String(describing: PortableObservationTracking.Event.Kind.didSet) == "didSet")

        #expect(PortableObservationTracking.Event.Kind.willSet == .willSet)
        #expect(PortableObservationTracking.Event.Kind.didSet != .willSet)
        #expect(String(describing: PortableObservationTracking.Event.Kind.willSet) == "willSet")
    }

    @MainActor
    @Test
    func portableObservationTracksCallbackReads() async {
        let model = CounterModel()
        let rendered = RenderedValue(ScopePass(kind: .didSet, value: -1, isEnabled: false))

        let token = withPortableContinuousObservation(options: .didSet) { event in
            rendered.set(
                ScopePass(
                    kind: event.kind,
                    value: model.value,
                    isEnabled: model.isEnabled
                )
            )
        }
        let passes = await token.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == ScopePass(kind: .initial, value: 0, isEnabled: false))

        model.value = 1
        #expect(await cursor.next() == ScopePass(kind: .didSet, value: 1, isEnabled: false))
    }

    @MainActor
    @Test
    func cancellationDeliversAnAlreadyTriggeredChange() async {
        let model = MainActorCounterModel()
        let rendered = RenderedValue<[Int]>([])
        let token = withPortableContinuousObservation(options: .didSet) { _ in
            rendered.set(rendered.value + [model.value])
        }
        let passes = await token.values { rendered.value }
        #expect(await passes.waitUntilValue([0]))
        model.value = 1
        token.cancel()
        #expect(await passes.waitUntilValue([0, 1]))
        #expect(await waitUntilCondition { !passes.isActive })
    }

    @MainActor
    @Test
    func discardedPortableObservationTokenDeliversInitialPassAndReleasesCallback() async {
        let rendered = RenderedValue(false)
        let capture = WeakBox<CounterModel>()
        do {
            let model = CounterModel()
            capture.value = model
            _ = withPortableContinuousObservation(options: .didSet) { _ in
                _ = model.value
                rendered.set(true)
            }
        }
        #expect(await waitUntilMainActorCondition { capture.value == nil })
        #expect(rendered.value)
    }

    @MainActor
    @Test
    func portableObservationMatchesReportsTriggerKeyPaths() async {
        let model = CounterModel()
        let rendered = RenderedValue("")

        let token = withPortableContinuousObservation(options: .didSet) { event in
            _ = model.value
            _ = model.secondaryValue
            rendered.set(
                "\(event.kind):value:\(event.matches(\CounterModel.value)):secondary:\(event.matches(\CounterModel.secondaryValue))"
            )
        }
        let passes = await token.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == "initial:value:false:secondary:false")

        model.value = 1
        #expect(await cursor.next() == "didSet:value:true:secondary:false")

        model.secondaryValue = 2
        #expect(await cursor.next() == "didSet:value:false:secondary:true")
    }

    @MainActor
    @Test
    func observeReturnCanBeIgnoredWithoutCancellingObservation() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(-1)
        defer { observations.cancelAll() }

        observations.observe(model) { _, model in
            rendered.set(model.value)
        }

        #expect(await waitUntilCondition { rendered.value == 0 })

        model.value = 1
        #expect(await waitUntilCondition { rendered.value == 1 })
    }

    @MainActor
    @Test
    func initialPassTracksWritesBeforeTheCallerYields() async {
        let model = MainActorCounterModel()
        let rendered = RenderedValue(ScopePass(kind: .initial, value: -1, isEnabled: false))

        let token = withPortableContinuousObservation(options: .didSet) { event in
            MainActor.assertIsolated()
            rendered.set(
                ScopePass(
                    kind: event.kind,
                    value: model.value,
                    isEnabled: model.isEnabled
                )
            )
        }
        #expect(rendered.value == ScopePass(kind: .initial, value: 0, isEnabled: false))

        model.value = 3
        let passes = await token.values {
            MainActor.assertIsolated()
            return rendered.value
        }

        #expect(await passes.waitUntilValue(ScopePass(kind: .didSet, value: 3, isEnabled: false)))

        model.value = 1
        #expect(await passes.waitUntilValue(ScopePass(kind: .didSet, value: 1, isEnabled: false)))
        #expect(passes.latestValue == ScopePass(kind: .didSet, value: 1, isEnabled: false))

        model.isEnabled = true
        #expect(await passes.waitUntilValue(ScopePass(kind: .didSet, value: 1, isEnabled: true)))
        #expect(passes.latestValue == ScopePass(kind: .didSet, value: 1, isEnabled: true))
    }

    @MainActor
    @Test
    func observationScopeObservePreservesCallerIsolationThroughForwardingWrapper() async {
        let model = MainActorCounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(-1)
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { _, model in
            MainActor.assertIsolated()
            rendered.set(model.value)
        }

        let values = await delivery.values {
            MainActor.assertIsolated()
            return rendered.value
        }
        var cursor = ObservedValuesCursor(values)

        #expect(await cursor.next() == 0)

        model.value = 2
        #expect(await cursor.next() == 2)
        #expect(values.snapshot() == [0, 2])
    }

    @MainActor
    @Test
    func deliveryValuesWaitForRenderedState() async {
        let model = CounterModel()
        model.name = "Loading"
        let observations = ObservationScope()
        let renderedTitle = RenderedValue("")
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { _, model in
            renderedTitle.set(model.name)
        }
        let titles = await delivery.values {
            renderedTitle.value
        }

        #expect(await titles.waitUntilValue("Loading"))

        model.name = "Loaded"
        #expect(await titles.waitUntilValue("Loaded"))
        #expect(titles.snapshot() == ["Loading", "Loaded"])
    }

    @Test
    func firstSampleFollowsTrackingInstallationAcrossActors() async throws {
        let models = (0..<50000).map { _ in LockedCounterModel() }
        let rendered = RenderedValue(-1)
        let token = withPortableContinuousObservation(options: .didSet) { _ in
            for model in models { _ = model.value }
            rendered.set(models[0].value)
        }
        let values = await token.values { rendered.value }
        try #require(await values.waitUntilValue(0))
        models[0].value = 1
        #expect(await values.waitUntilValue(1))
        token.cancel()
    }

    @Test
    func deliveryValuesSampleSynchronousInitialRender() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(-1)
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { _, model in
            rendered.set(model.value)
        }
        let values = await delivery.values {
            rendered.value
        }

        #expect(await values.waitUntilValue(0))
    }

    @MainActor
    @Test
    func deliveryValuesHonorClosureIsolationForImmediateAndLaterSamples() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let sampleProbe = MainActorSampleProbe()
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { _, model in
            _ = model.value
        }
        let samples = await delivery.values { @MainActor in
            sampleProbe.next()
        }

        #expect(await samples.waitUntilValue(1))

        model.value = 1
        #expect(await samples.waitUntilValue(2))
    }

    @MainActor
    @Test
    func deliveryValuesRegisteredAfterCompletedDeliverySampleBeforeLaterMutation() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(-1)
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { _, model in
            rendered.set(model.value)
        }

        #expect(await waitUntilCondition { delivery.isIdleAfterCompletedDelivery })

        let values = await delivery.values {
            rendered.value
        }
        model.value = 1

        #expect(await values.waitUntilValue(1))
        #expect(values.snapshot() == [0, 1])
    }

    @Test
    func didSetPassReadsValueAfterMutationBody() async {
        let model = DelayedMutationCounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(ScopePass(kind: .initial, value: -1, isEnabled: false))
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { event, model in
            rendered.set(
                ScopePass(
                    kind: event.kind,
                    value: model.value,
                    isEnabled: false
                )
            )
        }
        let passes = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == ScopePass(kind: .initial, value: 0, isEnabled: false))

        model.value = 7
        #expect(await cursor.next() == ScopePass(kind: .didSet, value: 7, isEnabled: false))
        #expect(passes.latestValue == ScopePass(kind: .didSet, value: 7, isEnabled: false))
    }

    @MainActor
    @Test
    func samplerlessDeliveryRegisteredAfterDidSetSamplesLatestRender() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(ScopePass(kind: .initial, value: -1, isEnabled: false))
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { event, model in
            rendered.set(
                ScopePass(
                    kind: event.kind,
                    value: model.value,
                    isEnabled: false
                )
            )
        }

        #expect(await waitUntilCondition { delivery.isIdleAfterCompletedDelivery })
        model.value = 1
        #expect(await waitUntilCondition {
            rendered.value == ScopePass(kind: .didSet, value: 1, isEnabled: false)
        })
        #expect(await waitUntilCondition {
            delivery.isIdleAfterCompletedDelivery
        })

        let values = await delivery.values {
            rendered.value
        }

        #expect(values.snapshot() == [ScopePass(kind: .didSet, value: 1, isEnabled: false)])
    }

    @MainActor
    @Test
    func willSetOptionDeliversWillSetPass() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(PortableObservationTracking.Event.Kind.didSet)
        defer { observations.cancelAll() }

        let delivery = observations.observe(model, options: .willSet) { event, model in
            _ = model.value
            rendered.set(event.kind)
        }
        let kinds = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(kinds)

        #expect(await cursor.next() == .initial)

        model.value = 1

        #expect(await cursor.next() == .willSet)
        #expect(kinds.snapshot() == [.initial, .willSet])
    }

    @MainActor
    @Test
    func mutationOptionsPreferDidSetContinuousPass() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue("")
        defer { observations.cancelAll() }

        let delivery = observations.observe(model, options: [.willSet, .didSet]) { event, model in
            _ = model.value
            rendered.set("\(event.kind):\(event.matches(\CounterModel.value))")
        }
        let passes = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == "initial:false")

        model.value = 1

        #expect(await cursor.next() == "didSet:true")
        #expect(await cursor.next(timeout: .milliseconds(100)) == nil)
        #expect(passes.snapshot() == ["initial:false", "didSet:true"])
    }

    @MainActor
    @Test
    func combinedOptionsCanDeliverWillSetBeforeDidSet() async {
        let model = CounterModel()
        let registrar = ObservationRegistrar()
        let rendered = RenderedValue("")
        let token = withPortableContinuousObservation(options: [.willSet, .didSet]) { event in
            registrar.access(model, keyPath: \CounterModel.value)
            rendered.set("\(event.kind):\(event.matches(\CounterModel.value))")
        }
        var cursor = ObservedValuesCursor(await token.values { rendered.value })
        #expect(await cursor.next() == "initial:false")

        registrar.willSet(model, keyPath: \CounterModel.value)
        #expect(await cursor.next() == "willSet:true")
        registrar.didSet(model, keyPath: \CounterModel.value)
        #expect(await cursor.next() == "didSet:true")
    }

    @MainActor
    @Test
    func willSetTracksNewReadsBeforeTheWriteCompletes() async {
        let model = CounterModel()
        let registrar = ObservationRegistrar()
        let rendered = RenderedValue("")
        let token = withPortableContinuousObservation(options: [.willSet, .didSet]) { event in
            if event.kind == .initial {
                registrar.access(model, keyPath: \CounterModel.value)
            } else {
                registrar.access(model, keyPath: \CounterModel.secondaryValue)
            }
            if event.kind == .willSet, event.matches(\CounterModel.secondaryValue) {
                registrar.didSet(model, keyPath: \CounterModel.secondaryValue)
            }
            rendered.set("\(event.kind):\(event.matches(\CounterModel.secondaryValue))")
        }
        var cursor = ObservedValuesCursor(await token.values { rendered.value })
        #expect(await cursor.next() == "initial:false")
        registrar.willSet(model, keyPath: \CounterModel.value)
        #expect(await cursor.next() == "willSet:false")
        registrar.willSet(model, keyPath: \CounterModel.secondaryValue)
        #expect(await cursor.next() == "willSet:true")
        #expect(await cursor.next() == "didSet:true")
        registrar.didSet(model, keyPath: \CounterModel.value)
        token.cancel()
    }

    @MainActor
    @Test(arguments: [false, true])
    func overlappingWritesCompleteAfterTheCallbackChangesDependencies(coalesce: Bool) async {
        let model = CounterModel()
        let registrar = ObservationRegistrar()
        let rendered = RenderedValue("")
        let token = withPortableContinuousObservation(options: [.willSet, .didSet]) { event in
            if event.kind == .initial {
                registrar.access(model, keyPath: \CounterModel.value)
            } else if event.kind == .willSet, event.matches(\CounterModel.value) {
                registrar.access(model, keyPath: \CounterModel.secondaryValue)
            } else {
                _ = model.isEnabled
            }
            rendered.set("\(event.kind):\(event.matches(\CounterModel.secondaryValue))")
        }
        var cursor = ObservedValuesCursor(await token.values { rendered.value })
        #expect(await cursor.next() == "initial:false")
        registrar.willSet(model, keyPath: \CounterModel.value)
        #expect(await cursor.next() == "willSet:false")
        if coalesce {
            registrar.didSet(model, keyPath: \CounterModel.value)
            registrar.willSet(model, keyPath: \CounterModel.secondaryValue)
        } else {
            registrar.willSet(model, keyPath: \CounterModel.secondaryValue)
            #expect(await cursor.next() == "willSet:true")
            registrar.didSet(model, keyPath: \CounterModel.value)
        }
        #expect(await cursor.next() == "didSet:false")
        registrar.didSet(model, keyPath: \CounterModel.secondaryValue)
        #expect(await cursor.next() == "didSet:true")
        token.cancel()
    }

    @MainActor
    @Test
    func didSetDuringWillSetDeliveryStillRendersTheCommittedValue() async {
        let model = CounterModel()
        let registrar = ObservationRegistrar()
        let rendered = RenderedValue<[String]>([])
        let token = withPortableContinuousObservation(options: [.willSet, .didSet]) { event in
            registrar.access(model, keyPath: \CounterModel.value)
            rendered.set(rendered.value + ["\(event.kind):\(model.value)"])
            if event.kind == .willSet {
                model.value = 1
                registrar.didSet(model, keyPath: \CounterModel.value)
            }
        }
        let passes = await token.values { rendered.value }
        registrar.willSet(model, keyPath: \CounterModel.value)
        #expect(await passes.waitUntilValue(["initial:0", "willSet:0", "didSet:1"]))
        token.cancel()
    }

    @MainActor
    @Test
    func didSetTrackingIsCancelledAfterEachChange() async {
        let model = MainActorCounterModel()
        let rendered = RenderedValue(ScopePass(kind: .initial, value: -1, isEnabled: false))

        let token = withPortableContinuousObservation(options: .didSet) { event in
            MainActor.assertIsolated()
            rendered.set(
                ScopePass(
                    kind: event.kind,
                    value: model.value,
                    isEnabled: false
                )
            )
        }

        let passes = await token.values {
            MainActor.assertIsolated()
            return rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == ScopePass(kind: .initial, value: 0, isEnabled: false))

        model.value = 1
        #expect(await cursor.next() == ScopePass(kind: .didSet, value: 1, isEnabled: false))

        model.value = 2
        #expect(await cursor.next() == ScopePass(kind: .didSet, value: 2, isEnabled: false))
        #expect(await cursor.next(timeout: .milliseconds(100)) == nil)

        #expect(
            passes.snapshot() == [
                ScopePass(kind: .initial, value: 0, isEnabled: false),
                ScopePass(kind: .didSet, value: 1, isEnabled: false),
                ScopePass(kind: .didSet, value: 2, isEnabled: false),
            ]
        )
    }

    @Test
    func emptyOptionsDeliverOnlyInitialEvent() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(ScopePass(kind: .initial, value: -1, isEnabled: false))
        defer { observations.cancelAll() }

        let delivery = observations.observe(model, options: []) { event, model in
            rendered.set(
                ScopePass(
                    kind: event.kind,
                    value: model.value,
                    isEnabled: model.isEnabled
                )
            )
        }
        let passes = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == ScopePass(kind: .initial, value: 0, isEnabled: false))
        #expect(delivery.isActive)

        model.value = 1
        #expect(passes.snapshot() == [ScopePass(kind: .initial, value: 0, isEnabled: false)])
        #expect(await cursor.next(timeout: .milliseconds(100)) == nil)
    }

    @available(anyAppleOS 27.0, *)
    @MainActor
    @Test
    func deinitObservesReleaseOfATrackedChild() async {
        let model = ChildContainerModel()
        let weakChild = WeakChildProbeModelBox()
        do {
            let child = ChildProbeModel(value: 7)
            weakChild.value = child
            model.child = child
        }
        let observations = ObservationScope()
        let rendered = RenderedValue(PortableObservationTracking.Event.Kind.didSet)
        defer { observations.cancelAll() }

        let delivery = observations.observe(model, options: .deinit) { event, model in
            if let child = model.child {
                _ = child.value
            }
            rendered.set(event.kind)
        }
        let kinds = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(kinds)

        #expect(await cursor.next() == .initial)

        model.child = nil
        #expect(await waitUntilCondition { weakChild.value == nil })
        #expect(await cursor.next() == .deinit)
    }

    @Test
    @available(anyAppleOS 27.0, *)
    @MainActor
    func continuousTrackingRearmsAfterMutationAndDeinit() async {
        let model = CounterModel()
        let child = WeakChildProbeModelBox()
        var owner: ChildProbeModel? = ChildProbeModel(value: 1)
        child.value = owner
        let rendered = RenderedValue<[String]>([])
        let token = withPortableContinuousObservation(options: [.didSet, .deinit]) { event in
            _ = child.value?.value
            rendered.set(rendered.value + ["\(event.kind):\(model.value):\(event.matches(\CounterModel.value))"])
        }
        let passes = await token.values { rendered.value }
        model.value = 1
        let beforeRelease = ["initial:0:false", "didSet:1:true"]
        #expect(await passes.waitUntilValue(beforeRelease))

        withExtendedLifetime(owner) {}
        owner = nil
        #expect(await passes.waitUntilValue(beforeRelease + ["deinit:1:false"]))
        model.value = 2
        #expect(await passes.waitUntilValue(beforeRelease + ["deinit:1:false", "didSet:2:true"]))
        token.cancel()
    }

    @Test
    func deliveryCompletionRetainsDeliveryUntilQueuedSamplingFinishes() async {
        var delivery: ObservationDelivery? = ObservationDelivery()
        let weakDelivery = WeakBox<ObservationDelivery>()
        weakDelivery.value = delivery

        let values = await delivery!._registerValuesForTesting(beforeImmediateSample: {}) {
            "sampled"
        }

        #expect(delivery!.beginDelivery() == true)
        let completion = delivery!.endDelivery()
        delivery!.finish()
        delivery = nil

        #expect(weakDelivery.value != nil)

        await completion.sampleAndFinish()

        #expect(values.snapshot() == ["sampled"])
        #expect(values.isActive == false)
    }

    @Test
    func sameValueReassignmentDoesNotRecordAnotherObservedValue() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(-1)
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { _, model in
            rendered.set(model.value)
        }
        let values = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(values)

        #expect(await cursor.next() == 0)
        model.value = 0
        #expect(await cursor.next(timeout: .milliseconds(100)) == nil)
        #expect(values.snapshot() == [0])
    }

    @MainActor
    @Test
    func samplerReadsDoNotBecomeObservationDependencies() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(-1)
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { _, model in
            rendered.set(model.value)
        }
        let sampledEnabledValues = await delivery.values {
            model.isEnabled
        }
        var cursor = ObservedValuesCursor(sampledEnabledValues)

        #expect(await cursor.next() == false)

        model.isEnabled = true
        #expect(await cursor.next(timeout: .milliseconds(100)) == nil)

        model.value = 1
        #expect(await cursor.next() == true)
        #expect(rendered.value == 1)
        #expect(sampledEnabledValues.snapshot() == [false, true])
    }

    @MainActor
    @Test
    func matchesReportsTriggerKeyPaths() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue("")
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { event, model in
            _ = model.value
            _ = model.secondaryValue
            rendered.set(
                "\(event.kind):value:\(event.matches(\CounterModel.value)):secondary:\(event.matches(\CounterModel.secondaryValue))"
            )
        }
        let passes = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == "initial:value:false:secondary:false")

        model.value = 1
        #expect(await cursor.next() == "didSet:value:true:secondary:false")

        model.secondaryValue = 2
        #expect(await cursor.next() == "didSet:value:false:secondary:true")
    }

    @MainActor
    @Test
    func matchesReportsTriggerKeyPathOnWillSetPass() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue("")
        defer { observations.cancelAll() }

        let delivery = observations.observe(model, options: .willSet) { event, model in
            _ = model.value
            _ = model.secondaryValue
            rendered.set(
                "\(event.kind):value:\(event.matches(\CounterModel.value)):secondary:\(event.matches(\CounterModel.secondaryValue))"
            )
        }
        let passes = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == "initial:value:false:secondary:false")

        model.value = 1
        #expect(await cursor.next() == "willSet:value:true:secondary:false")
    }

    @MainActor
    @Test
    func mutationsDuringApplyPassAreNotObservedByCurrentTracking() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue("")
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { event, model in
            _ = model.value
            _ = model.secondaryValue
            rendered.set(
                "\(event.kind):value:\(event.matches(\CounterModel.value)):secondary:\(event.matches(\CounterModel.secondaryValue))"
            )
            if event.kind == .didSet, model.value == 1, model.secondaryValue == 0 {
                model.value = 2
                model.secondaryValue = 3
            }
        }
        let passes = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == "initial:value:false:secondary:false")

        model.value = 1
        #expect(await cursor.next() == "didSet:value:true:secondary:false")
        #expect(await cursor.next(timeout: .milliseconds(100)) == nil)
        #expect(model.value == 2)
        #expect(model.secondaryValue == 3)
    }

    @MainActor
    @Test
    func synchronousExternalMutationsDuringRearmCoalesceToOneStoredTrigger() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue("")
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { event, model in
            _ = model.value
            _ = model.secondaryValue
            rendered.set(
                "\(event.kind):value:\(event.matches(\CounterModel.value)):secondary:\(event.matches(\CounterModel.secondaryValue))"
            )
        }
        let passes = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == "initial:value:false:secondary:false")

        model.value = 1
        model.secondaryValue = 2

        #expect(await cursor.next() == "didSet:value:true:secondary:false")
        #expect(await cursor.next(timeout: .milliseconds(250)) == nil)
    }

    @MainActor
    @Test
    func synchronousExternalWillSetMutationsDuringRearmCoalesceToOneStoredTrigger() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue("")
        defer { observations.cancelAll() }

        let delivery = observations.observe(model, options: .willSet) { event, model in
            _ = model.value
            _ = model.secondaryValue
            rendered.set(
                "\(event.kind):value:\(event.matches(\CounterModel.value)):secondary:\(event.matches(\CounterModel.secondaryValue))"
            )
        }
        let passes = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == "initial:value:false:secondary:false")

        model.value = 1
        model.secondaryValue = 2

        #expect(await cursor.next() == "willSet:value:true:secondary:false")
        #expect(await cursor.next(timeout: .milliseconds(250)) == nil)
    }

    @MainActor
    @Test
    func synchronousExternalBothOptionMutationsDuringRearmUseDidSetContinuousPass() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue("")
        defer { observations.cancelAll() }

        let delivery = observations.observe(model, options: [.willSet, .didSet]) { event, model in
            _ = model.value
            _ = model.secondaryValue
            rendered.set(
                "\(event.kind):value:\(event.matches(\CounterModel.value)):secondary:\(event.matches(\CounterModel.secondaryValue))"
            )
        }
        let passes = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == "initial:value:false:secondary:false")

        model.value = 1
        model.secondaryValue = 2

        #expect(await cursor.next() == "didSet:value:true:secondary:false")
        #expect(await cursor.next(timeout: .milliseconds(250)) == nil)
    }

    @MainActor
    @Test
    func nextExternalMutationRetracksAfterApplyPassMutation() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let passes = RenderedValue<[String]>([])
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { event, model in
            passes.set(passes.value + ["\(event.kind):\(model.value)"])
            if event.kind == .didSet, model.value == 1 {
                model.value = 2
            }
        }

        let completedPasses = await delivery.values { passes.value }
        #expect(await completedPasses.waitUntilValue(["initial:0"]))
        model.value = 1

        #expect(await completedPasses.waitUntilValue(["initial:0", "didSet:1"]))

        model.value = 3
        #expect(await completedPasses.waitUntilValue(["initial:0", "didSet:1", "didSet:3"]))
    }

    @MainActor
    @Test
    func implicitTrackingRefreshesConditionalDependenciesAfterEachPass() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue("")
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { event, model in
            let loadedValue = model.isEnabled ? model.secondaryValue : model.value
            rendered.set("\(event.kind):enabled:\(model.isEnabled):loaded:\(loadedValue)")
        }
        let values = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(values)

        #expect(await cursor.next() == "initial:enabled:false:loaded:0")

        model.secondaryValue = 1
        #expect(await cursor.next(timeout: .milliseconds(100)) == nil)

        model.value = 2
        #expect(await cursor.next() == "didSet:enabled:false:loaded:2")

        model.isEnabled = true
        #expect(await cursor.next() == "didSet:enabled:true:loaded:1")

        model.value = 3
        #expect(await cursor.next(timeout: .milliseconds(100)) == nil)

        model.secondaryValue = 4
        #expect(await cursor.next() == "didSet:enabled:true:loaded:4")
    }

    @MainActor
    @Test
    func repeatedObserveFromSameCallSiteReplacesCallbackWithoutDuplicatingPipeline() async {
        let model = CounterModel()
        let observations = ObservationScope()
        defer { observations.cancelAll() }

        let first = await installReplacingObservation(
            observations: observations,
            model: model,
            label: "first"
        )
        var firstCursor = ObservedValuesCursor(first.values)
        #expect(await firstCursor.next() == "first:initial:0")

        let second = await installReplacingObservation(
            observations: observations,
            model: model,
            label: "second"
        )
        var secondCursor = ObservedValuesCursor(second.values)

        #expect(first.delivery.isActive == false)
        #expect(await waitUntilCondition { !first.values.isActive })
        #expect(await secondCursor.next() == "second:initial:0")

        model.value = 1
        #expect(await secondCursor.next() == "second:didSet:1")
        #expect(first.values.snapshot() == ["first:initial:0"])
        #expect(second.values.snapshot() == ["second:initial:0", "second:didSet:1"])
    }

    @MainActor
    @Test
    func repeatedObserveFromSameCallSiteRetracksReplacementCallbackBody() async {
        let model = CounterModel()
        let observations = ObservationScope()
        defer { observations.cancelAll() }

        let valuePasses = await installReplacingObservation(
            observations: observations,
            model: model,
            readTarget: .value,
            label: "value"
        )
        var valueCursor = ObservedValuesCursor(valuePasses.values)
        #expect(await valueCursor.next() == "value:initial:value:0")

        let enabledPasses = await installReplacingObservation(
            observations: observations,
            model: model,
            readTarget: .isEnabled,
            label: "enabled"
        )
        var enabledCursor = ObservedValuesCursor(enabledPasses.values)
        #expect(valuePasses.delivery.isActive == false)
        #expect(await waitUntilCondition { !valuePasses.values.isActive })
        #expect(await enabledCursor.next() == "enabled:initial:isEnabled:false")

        model.isEnabled = true
        #expect(await enabledCursor.next() == "enabled:didSet:isEnabled:true")

        model.value = 1
        #expect(await enabledCursor.next(timeout: .milliseconds(100)) == nil)
        #expect(
            enabledPasses.values.snapshot() == [
                "enabled:initial:isEnabled:false",
                "enabled:didSet:isEnabled:true",
            ]
        )
    }

    @MainActor
    @Test
    func repeatedObserveFromSameCallSiteWithDifferentOptionsReplacesPipeline() async {
        let model = CounterModel()
        let observations = ObservationScope()
        defer { observations.cancelAll() }

        let initialOnlyPasses = await installReplacingObservation(
            observations: observations,
            model: model,
            options: [],
            label: "initial"
        )
        var initialOnlyCursor = ObservedValuesCursor(initialOnlyPasses.values)
        #expect(await initialOnlyCursor.next() == "initial:initial:0")

        let didSetPasses = await installReplacingObservation(
            observations: observations,
            model: model,
            options: .didSet,
            label: "did"
        )
        var didSetCursor = ObservedValuesCursor(didSetPasses.values)
        #expect(await didSetCursor.next() == "did:initial:0")

        model.value = 1
        #expect(await didSetCursor.next() == "did:didSet:1")
        #expect(didSetPasses.values.snapshot() == ["did:initial:0", "did:didSet:1"])
    }

    @MainActor
    @Test
    func repeatedObserveFromSameCallSiteWithDifferentOwnerReplacesPipeline() async {
        let firstModel = CounterModel()
        let secondModel = CounterModel()
        let observations = ObservationScope()
        defer { observations.cancelAll() }

        let firstPasses = await installReplacingObservation(
            observations: observations,
            model: firstModel,
            label: "first"
        )
        var firstCursor = ObservedValuesCursor(firstPasses.values)
        #expect(await firstCursor.next() == "first:initial:0")

        let secondPasses = await installReplacingObservation(
            observations: observations,
            model: secondModel,
            label: "second"
        )
        var secondCursor = ObservedValuesCursor(secondPasses.values)
        #expect(firstPasses.delivery.isActive == false)
        #expect(await waitUntilCondition { !firstPasses.values.isActive })
        #expect(await secondCursor.next() == "second:initial:0")

        firstModel.value = 1
        #expect(await secondCursor.next(timeout: .milliseconds(100)) == nil)
        #expect(firstPasses.values.snapshot() == ["first:initial:0"])
        #expect(secondPasses.values.snapshot() == ["second:initial:0"])

        secondModel.value = 2
        #expect(await secondCursor.next() == "second:didSet:2")
        #expect(secondPasses.values.snapshot() == ["second:initial:0", "second:didSet:2"])
    }

    @MainActor
    @Test
    func observationsFromDifferentCallSitesCoexistAfterStoragePromotion() async {
        let model = CounterModel()
        let observations = ObservationScope()

        let renderedValue = RenderedValue("")
        let valueDelivery = observations.observe(model) { event, model in
            renderedValue.set("value:\(event.kind):\(model.value)")
        }
        let valuePasses = await valueDelivery.values {
            renderedValue.value
        }
        var valueCursor = ObservedValuesCursor(valuePasses)

        let renderedEnabled = RenderedValue("")
        let enabledDelivery = observations.observe(model) { event, model in
            renderedEnabled.set("enabled:\(event.kind):\(model.isEnabled)")
        }
        let enabledPasses = await enabledDelivery.values {
            renderedEnabled.value
        }
        var enabledCursor = ObservedValuesCursor(enabledPasses)

        #expect(await valueCursor.next() == "value:initial:0")
        #expect(await enabledCursor.next() == "enabled:initial:false")

        model.value = 1
        #expect(await valueCursor.next() == "value:didSet:1")
        #expect(await enabledCursor.next(timeout: .milliseconds(100)) == nil)

        model.isEnabled = true
        #expect(await enabledCursor.next() == "enabled:didSet:true")
        #expect(await valueCursor.next(timeout: .milliseconds(100)) == nil)

        observations.cancelAll()
        #expect(valueDelivery.isActive == false)
        #expect(enabledDelivery.isActive == false)
        #expect(await waitUntilCondition { !valuePasses.isActive })
        #expect(await waitUntilCondition { !enabledPasses.isActive })
    }

    @Test
    func cancelAllStopsLaterEventsAndFinishesSamplers() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(ScopePass(kind: .initial, value: -1, isEnabled: false))

        let delivery = observations.observe(model) { event, model in
            rendered.set(
                ScopePass(
                    kind: event.kind,
                    value: model.value,
                    isEnabled: model.isEnabled
                )
            )
        }
        let passes = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == ScopePass(kind: .initial, value: 0, isEnabled: false))
        observations.cancelAll()
        #expect(delivery.isActive == false)
        #expect(await waitUntilCondition { !passes.isActive })

        model.value = 1
        #expect(passes.snapshot() == [ScopePass(kind: .initial, value: 0, isEnabled: false)])
    }

    @Test
    func deliveryCancelStopsObservationAndFinishesSamplers() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(-1)
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { _, model in
            rendered.set(model.value)
        }
        let values = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(values)

        #expect(await cursor.next() == 0)
        delivery.cancel()
        #expect(delivery.isActive == false)
        #expect(await waitUntilCondition { !values.isActive })

        model.value = 1
        #expect(values.snapshot() == [0])
        #expect(rendered.value == 0)
    }

    @MainActor
    @Test
    func observedValuesCancelStopsSamplerOnly() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(-1)
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { _, model in
            rendered.set(model.value)
        }
        let firstValues = await delivery.values {
            rendered.value
        }
        var firstCursor = ObservedValuesCursor(firstValues)
        #expect(await firstCursor.next() == 0)

        firstValues.cancel()
        #expect(firstValues.isActive == false)
        #expect(delivery.isActive == true)

        let secondValues = await delivery.values {
            rendered.value
        }
        var secondCursor = ObservedValuesCursor(secondValues)
        #expect(await secondCursor.next() == 0)

        model.value = 1
        #expect(await secondCursor.next() == 1)
        #expect(firstValues.snapshot() == [0])
        #expect(secondValues.snapshot() == [0, 1])
    }

    @Test
    func deliveryFinishAfterCallbackStillSamplesCompletedRender() async {
        let delivery = ObservationDelivery()
        let rendered = RenderedValue(0)
        let values = await delivery.values {
            rendered.value
        }

        #expect(delivery.beginDelivery())
        rendered.set(1)
        let completion = delivery.endDelivery()

        delivery.finish()
        await completion.sampleAndFinish()

        #expect(values.snapshot() == [1])
        #expect(values.isActive == false)
        #expect(delivery.isActive == false)
    }

    @Test
    func deliveryValuesRegisteredDuringCompletedActiveDeliverySampleOnce() async {
        let delivery = ObservationDelivery()
        let rendered = RenderedValue(0)

        #expect(delivery.beginDelivery())
        rendered.set(1)
        let completion = delivery.endDelivery()

        let values = await delivery.values {
            rendered.value
        }
        #expect(values.snapshot() == [1])

        await completion.sampleAndFinish()

        #expect(values.snapshot() == [1])
        delivery.finish()
        #expect(values.isActive == false)
    }

    @Test
    func lateSamplerWaitsForCurrentCallbackWhilePreviousSampleIsPending() async {
        let delivery = ObservationDelivery()
        let rendered = RenderedValue(0)
        let first = await delivery.values { rendered.value }
        #expect(delivery.beginDelivery())
        let previous = delivery.endDelivery()

        #expect(delivery.beginDelivery())
        rendered.set(1)
        let late = await delivery.values { rendered.value }
        #expect(late.snapshot().isEmpty)
        rendered.set(2)
        let current = delivery.endDelivery()

        first.cancel()
        await previous.sampleAndFinish()
        await current.sampleAndFinish()
        #expect(late.snapshot() == [2])
        delivery.finish()
    }

    @Test
    func samplerlessLateValuesSampleSurvivesFinishBeforeImmediateSample() async {
        let delivery = ObservationDelivery()
        let rendered = RenderedValue(0)

        #expect(delivery.beginDelivery())
        rendered.set(1)
        let completion = delivery.endDelivery()
        await completion.sampleAndFinish()

        let values = await delivery._registerValuesForTesting(
            beforeImmediateSample: {
                delivery.finish()
            }
        ) {
            rendered.value
        }

        #expect(values.snapshot() == [1])
        #expect(values.isActive == false)
        #expect(delivery.isActive == false)
    }

    @Test
    func observedValuesCancelRejectsInFlightRecord() {
        let values = ObservedValues<Int>()

        #expect(values.beginDelivery())
        values.cancel()
        values.record(1)
        values.endDelivery()

        #expect(values.snapshot().isEmpty)
        #expect(values.isActive == false)
    }

    @Test
    func observedValuesFinishAllowsInFlightRecordBeforeFinishing() {
        let values = ObservedValues<Int>()

        #expect(values.beginDelivery())
        values.finish()
        values.record(1)
        values.endDelivery()

        #expect(values.snapshot() == [1])
        #expect(values.isActive == false)
    }

    @Test
    func samplerRegisteredDuringCancelledInitialPassReceivesItsRender() async {
        let delivery = ObservationDelivery()
        let rendered = RenderedValue(0)
        #expect(delivery.beginDelivery())
        delivery.cancel()
        let values = await delivery.values { rendered.value }

        rendered.set(1)
        let completion = delivery.endDelivery()
        delivery.finish()
        await completion.sampleAndFinish()
        #expect(values.snapshot() == [1])
        #expect(!values.isActive)
    }

    @Test
    func eventCancelStopsObservationDuringInitialPass() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(PortableObservationTracking.Event.Kind.didSet)
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { event, model in
            _ = model.value
            event.cancel()
            rendered.set(event.kind)
        }
        let kinds = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(kinds)

        #expect(await cursor.next() == .initial)
        #expect(delivery.isActive == false)
        #expect(await waitUntilCondition { !kinds.isActive })

        model.value = 1
        #expect(kinds.snapshot() == [.initial])
    }

    @MainActor
    @Test
    func eventCancelStopsDidSetObservationAfterSamplingCurrentPass() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(ScopePass(kind: .initial, value: -1, isEnabled: false))
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { event, model in
            rendered.set(
                ScopePass(
                    kind: event.kind,
                    value: model.value,
                    isEnabled: false
                )
            )
            if event.kind == .didSet {
                event.cancel()
            }
        }
        let passes = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == ScopePass(kind: .initial, value: 0, isEnabled: false))

        model.value = 1

        #expect(await cursor.next() == ScopePass(kind: .didSet, value: 1, isEnabled: false))
        #expect(delivery.isActive == false)

        model.value = 2

        #expect(await cursor.next(timeout: .milliseconds(100)) == nil)
        #expect(passes.snapshot() == [
            ScopePass(kind: .initial, value: 0, isEnabled: false),
            ScopePass(kind: .didSet, value: 1, isEnabled: false),
        ])
    }

    @MainActor
    @Test
    func deliveryCancelStopsDidSetObservation() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let rendered = RenderedValue(ScopePass(kind: .initial, value: -1, isEnabled: false))
        let cancellation = DeliveryCancellationProbe()
        defer { observations.cancelAll() }

        let returnedDelivery = observations.observe(model) { event, model in
            rendered.set(
                ScopePass(
                    kind: event.kind,
                    value: model.value,
                    isEnabled: false
                )
            )
            if event.kind == .didSet {
                cancellation.cancel()
            }
        }
        cancellation.set(returnedDelivery)
        let passes = await returnedDelivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(passes)

        #expect(await cursor.next() == ScopePass(kind: .initial, value: 0, isEnabled: false))

        model.value = 1

        #expect(await cursor.next() == ScopePass(kind: .didSet, value: 1, isEnabled: false))
        #expect(returnedDelivery.isActive == false)

        model.value = 2
        #expect(passes.snapshot() == [
            ScopePass(kind: .initial, value: 0, isEnabled: false),
            ScopePass(kind: .didSet, value: 1, isEnabled: false),
        ])
    }

    @MainActor
    @Test
    func cancelAllDuringSamplerlessDidSetStillAllowsLateSample() async {
        let model = CounterModel()
        let probe = ObservationScopeCancellationProbe()
        let observations = probe.observations
        let rendered = RenderedValue(ScopePass(kind: .initial, value: -1, isEnabled: false))
        let cancelled = RenderedValue(false)
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { event, model in
            rendered.set(
                ScopePass(
                    kind: event.kind,
                    value: model.value,
                    isEnabled: false
                )
            )
            if event.kind == .didSet {
                probe.cancelAll()
                cancelled.set(true)
            }
        }

        #expect(await waitUntilCondition { delivery.isIdleAfterCompletedDelivery })
        model.value = 1

        #expect(await waitUntilCondition {
            rendered.value == ScopePass(kind: .didSet, value: 1, isEnabled: false)
                && cancelled.value
        })
        #expect(delivery.isActive == false)
        #expect(await waitUntilCondition {
            delivery.isIdleAfterCompletedDelivery
        })

        let values = await delivery.values {
            rendered.value
        }
        #expect(values.snapshot() == [ScopePass(kind: .didSet, value: 1, isEnabled: false)])
        #expect(await waitUntilCondition { !values.isActive })
    }

    @Test
    func nativeScopeSurvivesConcurrentWriteAndReadStress() async {
        let result = await runRandomizedObservationStress(
            iterations: stressIterationCount(local: 20_000, ci: 200),
            seed: stressSeed(default: 0x26_00_00_00_00_00_00_01)
        ) { model, onObserved in
            withPortableContinuousObservation(options: .didSet) {
                _ in
                onObserved(model.value)
            }
        }

        #expect(result.completed == true)
        #expect(result.firstFailure == nil)
    }

    @Test
    func cancelAllDuringInitialCallbackStillSamplesInitialRender() async {
        let model = CounterModel()
        let probe = ObservationScopeCancellationProbe()
        let observations = probe.observations
        let rendered = RenderedValue(PortableObservationTracking.Event.Kind.didSet)
        defer { observations.cancelAll() }

        let delivery = observations.observe(model) { event, model in
            _ = model.value
            rendered.set(event.kind)
            probe.cancelAll()
        }
        let kinds = await delivery.values {
            rendered.value
        }
        var cursor = ObservedValuesCursor(kinds)

        #expect(await cursor.next() == .initial)
        #expect(delivery.isActive == false)
        #expect(await waitUntilCondition { !kinds.isActive })

        model.value = 1
        #expect(kinds.snapshot() == [.initial])
    }

    @Test
    func initialOnlyObservationRetainsCallbackUntilCancellation() async {
        let model = CounterModel()
        let observations = ObservationScope()
        let didDeinit = DeinitFlag()

        do {
            let probe = CallbackCaptureProbe {
                Task {
                    await didDeinit.mark()
                }
            }
            let rendered = RenderedValue(-1)
            let delivery = observations.observe(model, options: []) { _, model in
                probe.record(model.value)
                rendered.set(model.value)
            }
            let values = await delivery.values {
                rendered.value
            }
            var cursor = ObservedValuesCursor(values)
            #expect(await cursor.next() == 0)
        }

        #expect(await !didDeinit.didDeinit)
        observations.cancelAll()
        let releasedCallbackCapture = await waitWithTimeout {
            while !(await didDeinit.didDeinit) {
                if Task.isCancelled {
                    return false
                }
                await Task.yield()
            }
            return true
        }
        #expect(releasedCallbackCapture == true)
    }

    @Test
    func observeDoesNotRetainOwner() async {
        let observations = ObservationScope()
        let didDeinit = DeinitFlag()
        let weakModel = WeakDeinitProbeModelBox()

        do {
            let model = DeinitProbeCounterModel {
                Task {
                    await didDeinit.mark()
                }
            }
            weakModel.model = model
            observations.observe(model) { _, model in
                _ = model.value
            }
            #expect(await waitUntilCondition { weakModel.model != nil })
        }

        #expect(await waitUntilCondition { weakModel.model == nil })
        let observedDeinit = await waitWithTimeout {
            while !(await didDeinit.didDeinit) {
                if Task.isCancelled {
                    return false
                }
                await Task.yield()
            }
            return true
        }
        #expect(observedDeinit == true)
        observations.cancelAll()
    }

    @Test
    func ownerDeinitDoesNotCancelScopeOwnedDelivery() async {
        let observations = ObservationScope()
        let weakModel = WeakDeinitProbeModelBox()
        var delivery: PortableObservationTracking.Token?

        do {
            let model = DeinitProbeCounterModel {}
            weakModel.model = model
            delivery = observations.observe(model) { _, model in
                _ = model.value
            }
            let token = delivery
            #expect(await waitUntilCondition { token?.isIdleAfterCompletedDelivery == true })
        }

        #expect(await waitUntilCondition { weakModel.model == nil })
        #expect(delivery?.isActive == true)

        observations.cancelAll()
        #expect(delivery?.isActive == false)
    }

    @MainActor
    @Test
    func deliveryValuesSupportMainActorRenderedValues() async {
        let model = MainActorNonSendablePayloadModel()
        let rendered = RenderedValue(-1)

        let token = withPortableContinuousObservation { _ in
            MainActor.assertIsolated()
            rendered.set(model.payload.value)
        }

        #expect(rendered.value == 0)
        let other = token
        let values = await other.values {
            MainActor.assertIsolated()
            return rendered.value
        }
        var cursor = ObservedValuesCursor(values)

        #expect(await cursor.next() == 0)
        #expect(values.snapshot() == [0])

        model.payload = NonSendablePayload(value: 2)
        #expect(await cursor.next() == 2)
        other.cancel()
        #expect(!token.isActive)
        token.cancel()
        #expect(other.error == nil)
        #expect(values.snapshot() == [0, 2])
    }

    @Test
    func explicitCallbackIsolationOverridesTheCaller() async {
        let model = await MainActor.run { MainActorCounterModel() }
        let rendered = RenderedValue(-1)
        let token = withPortableContinuousObservation(options: .didSet) { @MainActor _ in
            MainActor.assertIsolated()
            rendered.set(model.value)
        }
        var cursor = ObservedValuesCursor(await token.values { rendered.value })
        #expect(await cursor.next() == 0)
        await MainActor.run { model.value = 1 }
        #expect(await cursor.next() == 1)
    }

    @Test
    func nonisolatedCallbackDoesNotRetainTheActorStoringItsToken() async {
        actor Owner {
            var token: PortableObservationTracking.Token?

            func start(_ model: CounterModel) {
                let read: @Sendable (borrowing PortableObservationTracking.Event) -> Void = { _ in
                    _ = model.value
                }
                token = withPortableContinuousObservation(apply: read)
            }
        }
        let weakOwner = WeakBox<Owner>()
        let model = CounterModel()
        do {
            let owner = Owner()
            weakOwner.value = owner
            await owner.start(model)
        }
        #expect(await waitUntilCondition { weakOwner.value == nil })
    }

    @Test
    func deliveryValuesUseCustomActorIsolationForCallbacksAndSamplers() async {
        let model = CounterModel()
        let probe = CustomActorObservationProbe()

        let observation = await probe.observe(model)
        var cursor = ObservedValuesCursor(observation.values)
        #expect(await cursor.next() == 0)

        model.value = 4
        #expect(await cursor.next() == 4)
        #expect(observation.values.snapshot() == [0, 4])
        await probe.cancelAll()
    }

    @Test
    func deliveryValuesTrackMultiplePassesOnCustomActorOwnedModel() async {
        let probe = CustomActorOwnedObservationProbe()

        let observation = await probe.observe()
        var cursor = ObservedValuesCursor(observation.values)
        #expect(await cursor.next() == 0)

        await probe.setValue(1)
        #expect(await cursor.next() == 1)

        await probe.setValue(2)
        #expect(await cursor.next() == 2)
        #expect(observation.values.snapshot() == [0, 1, 2])
        await probe.cancelAll()
    }

}

private enum ReplacementReadTarget {
    case value
    case isEnabled
}

private struct RenderedObservation<Value: Sendable>: Sendable {
    let delivery: PortableObservationTracking.Token
    let values: ObservedValues<Value>
}

private final class RenderedValue<Value: Sendable>: @unchecked Sendable {
    private let storage: Mutex<Value>

    init(_ value: Value) {
        storage = Mutex(value)
    }

    var value: Value {
        storage.withLock { $0 }
    }

    func set(_ value: Value) {
        storage.withLock { storedValue in
            storedValue = value
        }
    }
}

private final class DeliveryCancellationProbe: @unchecked Sendable {
    private let storage = Mutex<PortableObservationTracking.Token?>(nil)

    func set(_ delivery: PortableObservationTracking.Token) {
        storage.withLock { storedDelivery in
            storedDelivery = delivery
        }
    }

    func cancel() {
        let delivery = storage.withLock { storedDelivery in
            storedDelivery
        }
        delivery?.cancel()
    }
}

@MainActor
private final class MainActorSampleProbe: @unchecked Sendable {
    private var count = 0

    func next() -> Int {
        MainActor.assertIsolated()
        count += 1
        return count
    }
}

@MainActor
@discardableResult
private func installReplacingObservation(
    observations: ObservationScope,
    model: CounterModel,
    options: PortableObservationTracking.Options = .didSet,
    label: String
) async -> RenderedObservation<String> {
    let rendered = RenderedValue("")
    let delivery = observations.observe(model, options: options) { event, model in
        rendered.set("\(label):\(event.kind):\(model.value)")
    }
    let values = await delivery.values {
        rendered.value
    }
    return RenderedObservation(delivery: delivery, values: values)
}

@MainActor
@discardableResult
private func installReplacingObservation(
    observations: ObservationScope,
    model: MainActorCounterModel,
    options: PortableObservationTracking.Options = .didSet,
    label: String
) async -> RenderedObservation<String> {
    let rendered = RenderedValue("")
    let delivery = observations.observe(model, options: options) { event, model in
        MainActor.assertIsolated()
        rendered.set("\(label):\(event.kind):\(model.value)")
    }
    let values = await delivery.values {
        MainActor.assertIsolated()
        return rendered.value
    }
    return RenderedObservation(delivery: delivery, values: values)
}

@MainActor
@discardableResult
private func installReplacingObservation(
    observations: ObservationScope,
    model: CounterModel,
    readTarget: ReplacementReadTarget,
    label: String
) async -> RenderedObservation<String> {
    let rendered = RenderedValue("")
    let delivery = observations.observe(model) { event, model in
        switch readTarget {
        case .value:
            rendered.set("\(label):\(event.kind):value:\(model.value)")
        case .isEnabled:
            rendered.set("\(label):\(event.kind):isEnabled:\(model.isEnabled)")
        }
    }
    let values = await delivery.values {
        rendered.value
    }
    return RenderedObservation(delivery: delivery, values: values)
}

@MainActor
@discardableResult
private func installReplacingObservation(
    observations: ObservationScope,
    model: MainActorCounterModel,
    readTarget: ReplacementReadTarget,
    label: String
) async -> RenderedObservation<String> {
    let rendered = RenderedValue("")
    let delivery = observations.observe(model) { event, model in
        MainActor.assertIsolated()
        switch readTarget {
        case .value:
            rendered.set("\(label):\(event.kind):value:\(model.value)")
        case .isEnabled:
            rendered.set("\(label):\(event.kind):isEnabled:\(model.isEnabled)")
        }
    }
    let values = await delivery.values {
        MainActor.assertIsolated()
        return rendered.value
    }
    return RenderedObservation(delivery: delivery, values: values)
}

private actor CustomActorObservationProbe {
    private let rendered = RenderedValue(-1)
    private var tokens: [PortableObservationTracking.Token] = []

    func observe(_ model: CounterModel) async -> RenderedObservation<Int> {
        let token = withPortableContinuousObservation { _ in
            self.preconditionIsolated()
            self.rendered.set(model.value)
        }
        #expect(rendered.value == 0)
        tokens.append(token)

        let values = await token.values {
            self.preconditionIsolated()
            return self.rendered.value
        }
        return RenderedObservation(delivery: token, values: values)
    }

    func cancelAll() {
        for token in tokens {
            token.cancel()
        }
        tokens.removeAll()
    }
}

private actor CustomActorOwnedObservationProbe {
    private let model = PlainCounterModel()
    private let rendered = RenderedValue(-1)
    private var tokens: [PortableObservationTracking.Token] = []

    func observe() async -> RenderedObservation<Int> {
        let token = withPortableContinuousObservation { _ in
            self.preconditionIsolated()
            self.rendered.set(self.model.value)
        }
        #expect(rendered.value == 0)
        tokens.append(token)

        let values = await token.values {
            self.preconditionIsolated()
            return self.rendered.value
        }
        return RenderedObservation(delivery: token, values: values)
    }

    func setValue(_ value: Int) {
        preconditionIsolated()
        model.value = value
    }

    func cancelAll() {
        for token in tokens {
            token.cancel()
        }
        tokens.removeAll()
    }
}

private struct ObservedValuesCursor<Value: Sendable> {
    private let values: ObservedValues<Value>
    private var nextIndex = 0

    init(_ values: ObservedValues<Value>) {
        self.values = values
    }

    mutating func next(timeout: Duration = .seconds(5)) async -> Value? {
        let snapshot = values.snapshot()
        if nextIndex < snapshot.count {
            defer {
                nextIndex += 1
            }
            return snapshot[nextIndex]
        }

        guard let value = await values.waitUntilNewValue(after: nextIndex, timeout: timeout) else {
            return nil
        }
        nextIndex += 1
        return value
    }
}
