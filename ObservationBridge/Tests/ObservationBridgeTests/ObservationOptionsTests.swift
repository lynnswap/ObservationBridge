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
}
