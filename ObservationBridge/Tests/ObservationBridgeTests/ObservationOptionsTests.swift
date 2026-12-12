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
            let value: Int
        }

        let model = CounterModel()
        let events = Mutex<[String]>([])
        var reads = 0
        let output = withPortableObservationTracking(options: options) {
            reads += 1
            return Output(value: model.value)
        } onChange: { event in
            #expect(event.matches(\CounterModel.value) == true)
            #expect(event.matches(\CounterModel.secondaryValue) == false)
            events.withLock { $0.append("\(event.kind):\(model.value)") }
        }

        #expect(output.value == 0)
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
        #expect(reads == 1)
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

    @Test
    func throwingApplyPreservesFailureAndDoesNotObserveChanges() {
        enum Failure: Error { case failed }
        struct Lookup: Observable {
            let registrar = ObservationRegistrar()

            subscript(_ key: NSObject) -> Int {
                registrar.access(self, keyPath: \Self.[key])
                return 0
            }
        }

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
        let value = withPortableObservationTracking(options: .deinit) {
            model.child?.value
        } onChange: { event in
            #expect(event.matches(\ChildProbeModel.value) == false)
            kinds.withLock { $0.append(event.kind) }
        }
        #expect(value == 7)
        model.child = nil
        #expect(kinds.withLock { $0 } == [.deinit])
    }
}
