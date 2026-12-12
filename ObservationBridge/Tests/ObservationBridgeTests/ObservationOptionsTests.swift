import Foundation
import Observation
import Synchronization
import Testing
@testable import ObservationBridge

@Suite
final class ObservationOptionsTests {
    @Test
    func emptyOptionsAndCombinedMutationOptions() {
        #expect(!PortableObservationTracking.Options().contains(.didSet))

        let options: PortableObservationTracking.Options = [.willSet, .didSet]
        #expect(options.contains(.willSet))
        #expect(options.contains(.didSet))
    }

    @Test(arguments: [
        PortableObservationTracking.Options(),
        .willSet,
        .didSet,
        [.willSet, .didSet],
    ])
    func oneShotTrackingDeliversSelectedEventsSynchronously(options: PortableObservationTracking.Options) {
        struct Output: ~Copyable {
            let count: Int
        }

        let model = CounterModel()
        let events = Mutex<[String]>([])
        var reads = 0
        let result = withPortableObservationTracking(options: options) {
            reads += 1
            return Output(count: model.value)
        } onChange: { event in
            #expect(event.matches(\CounterModel.value) == true)
            #expect(event.matches(\CounterModel.secondaryValue) == false)
            events.withLock { $0.append("\(event.kind):\(model.value)") }
        }

        #expect(events.withLock { $0.isEmpty })
        model.secondaryValue = 1
        #expect(events.withLock { $0.isEmpty })

        model.value = 1
        var expected: [String] = []
        if options.contains(.willSet) { expected.append("willSet:0") }
        if options.contains(.didSet) { expected.append("didSet:1") }
        #expect(events.withLock { $0 } == expected)

        model.value = 2
        #expect(events.withLock { $0 } == expected)
        #expect(result.error == nil)
        let output = result.value
        #expect(output.count == 0)
        #expect(reads == 1)
    }

    @Test(arguments: [false, true])
    func trackingFailureReturnsTheReadExactlyOnce(afterRead: Bool) {
        enum Failure: Error { case lookup, invocation }
        var reads = 0
        let result = trackOnce {
            reads += 1
            return reads
        } onChange: { _ in
            Issue.record("Failed tracking must not deliver changes")
        } makeTrackingOperation: { _ in
            guard afterRead else { throw Failure.lookup }
            return { read in
                read()
                throw Failure.invocation
            }
        }

        #expect(reads == 1)
        #expect(result.value == 1)
        #expect(result.error as? Failure == (afterRead ? .invocation : .lookup))
    }

    @Test
    func keepingTheResultReleasesCallbackCapturesAfterDelivery() {
        let model = CounterModel()
        let capture = WeakChildProbeModelBox()
        func observe() -> PortableObservationTracking.TrackingResult<Int> {
            let child = ChildProbeModel(value: 0)
            capture.value = child
            return withPortableObservationTracking(options: .didSet) {
                model.value
            } onChange: { _ in
                child.value += 1
            }
        }

        let result = observe()
        #expect(capture.value != nil)
        model.value = 1
        #expect(capture.value == nil)
        #expect(result.error == nil)
    }

    @Test
    func cancellingWillSetStopsDidSetForAllTrackedObjects() {
        let first = CounterModel()
        let second = CounterModel()
        let kinds = Mutex<[PortableObservationTracking.Event.Kind]>([])
        withPortableObservationTracking(options: [.willSet, .didSet]) {
            _ = first.value
            _ = second.secondaryValue
        } onChange: { event in
            kinds.withLock { $0.append(event.kind) }
            event.cancel()
        }

        first.value = 1
        second.secondaryValue = 1
        #expect(kinds.withLock { $0 } == [.willSet])
    }

    private struct Lookup: Observable {
        let registrar = ObservationRegistrar()

        subscript(_ key: NSObject) -> Int {
            registrar.access(self, keyPath: \Self.[key])
            return 0
        }
    }

    @Test
    func releasingAKeyDuringCancellationCanTriggerAnotherObservation() async {
        final class Key: NSObject {
            let model: CounterModel
            init(model: CounterModel) { self.model = model }
            deinit { model.value += 1 }
        }
        let lookup = Lookup()
        let model = CounterModel()
        let rendered = Mutex(-1)
        let observer = withPortableContinuousObservation { _ in rendered.withLock { $0 = model.value } }
        let token = withPortableContinuousObservation { _ in _ = lookup[Key(model: model)] }
        let values = await observer.values { rendered.withLock { $0 } }
        token.cancel()
        #expect(model.value == 1)
        #expect(await values.waitUntilValue(1))
        observer.cancel()
    }

    @available(anyAppleOS 27.0, *)
    @MainActor
    @Test
    func replacingWillSetReadsStopsTrackingThePreviousChild() async {
        let model = CounterModel()
        let registrar = ObservationRegistrar()
        let child = WeakChildProbeModelBox()
        var owner: ChildProbeModel? = ChildProbeModel(value: 1)
        child.value = owner
        let rendered = Mutex<[PortableObservationTracking.Event.Kind]>([])
        let token = withPortableContinuousObservation(options: [.willSet, .didSet, .deinit]) { event in
            registrar.access(model, keyPath: \CounterModel.value)
            registrar.access(model, keyPath: \CounterModel.secondaryValue)
            if event.kind == .willSet, event.matches(\CounterModel.value) { _ = child.value?.value }
            rendered.withLock { $0.append(event.kind) }
        }
        let passes = await token.values { rendered.withLock { $0 } }
        registrar.willSet(model, keyPath: \CounterModel.value)
        #expect(await passes.waitUntilValue([.initial, .willSet]))
        registrar.willSet(model, keyPath: \CounterModel.secondaryValue)
        #expect(await passes.waitUntilValue([.initial, .willSet, .willSet]))
        withExtendedLifetime(owner) {}
        owner = nil
        registrar.didSet(model, keyPath: \CounterModel.secondaryValue)
        registrar.didSet(model, keyPath: \CounterModel.value)
        #expect(await passes.waitUntilValue([.initial, .willSet, .willSet, .didSet]))
        token.cancel()
    }

    @Test
    func cancellingBeforeAnyChangeReleasesTrackedKeys() {
        let lookup = Lookup()
        let trackedKey = WeakBox<NSObject>()
        let token = withPortableContinuousObservation { _ in
            let key = NSObject()
            trackedKey.value = key
            _ = lookup[key]
        }
        #expect(trackedKey.value != nil)
        token.cancel()
        #expect(trackedKey.value == nil)
    }

    @available(anyAppleOS 27.0, *)
    @Test
    func cancellingNestedObservationDoesNotInvalidateOuterReads() {
        let model = CounterModel()
        let didChange = Mutex(false)
        let inner = withObservationTracking {
            withPortableContinuousObservation(options: [.didSet, .deinit]) { _ in
                _ = model.value
            }
        } onChange: {
            didChange.withLock { $0 = true }
        }
        inner.cancel()
        #expect(!didChange.withLock { $0 })
        model.value = 1
        #expect(didChange.withLock { $0 })
    }

    @available(anyAppleOS 27.0, *)
    @Test
    func deinitReleasesEarlierMutationRegistrationsOnSurvivingObjects() async {
        let lookup = Lookup()
        let trackedKey = WeakBox<NSObject>()
        let child = WeakChildProbeModelBox()
        var owner: ChildProbeModel? = ChildProbeModel(value: 1)
        child.value = owner
        let token = withPortableContinuousObservation(options: [.didSet, .deinit]) { event in
            if event.kind == .initial {
                let key = NSObject()
                trackedKey.value = key
                _ = lookup[key]
                _ = child.value?.value
            }
        }
        #expect(trackedKey.value != nil)
        withExtendedLifetime(owner) {}
        owner = nil
        #expect(await waitUntilCondition { trackedKey.value == nil })
        token.cancel()
    }

    @Test
    func throwingApplyPreservesFailureAndDoesNotObserveChanges() {
        enum Failure: Error { case failed }
        let model = CounterModel()
        let lookup = Lookup()
        weak var trackedKey: NSObject?
        do {
            try withPortableObservationTracking(options: .didSet) { () throws(Failure) in
                let key = NSObject()
                trackedKey = key
                _ = lookup[key]
                _ = model.value
                throw .failed
            } onChange: { _ in
                Issue.record("A failed read must not deliver changes")
            }
            Issue.record("Expected the read to throw")
        } catch {
            let failure: Failure = error
            #expect(failure == .failed)
        }
        // An installed observer retains its key path and the subscript argument.
        #expect(trackedKey == nil)
        model.value = 1
    }

    @available(anyAppleOS 27.0, *)
    @Test
    func oneShotTrackingForwardsDeinitializationWithoutAKeyPath() {
        let model = ChildContainerModel()
        model.child = ChildProbeModel(value: 7)
        let kinds = Mutex<[PortableObservationTracking.Event.Kind]>([])
        let result = withPortableObservationTracking(options: .deinit) {
            model.child?.value
        } onChange: { event in
            #expect(event.matches(\ChildProbeModel.value) == false)
            kinds.withLock { $0.append(event.kind) }
        }
        #expect(result.value == 7)
        model.child = nil
        #expect(kinds.withLock { $0 } == [.deinit])
        #expect(result.error == nil)
    }
}
