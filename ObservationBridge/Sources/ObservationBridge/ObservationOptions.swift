import Observation

/// A namespace for portable observation types.
public struct PortableObservationTracking: Sendable {}

extension PortableObservationTracking {
    /// Notifications requested by one-shot and continuous observation.
    ///
    /// A single mutation can deliver both ``willSet`` and ``didSet`` during
    /// one-shot tracking. Continuous observation can coalesce them into one pass.
    public struct Options: OptionSet, Sendable, Hashable {
        /// The bit mask representing the selected event options.
        public let rawValue: UInt8

        /// Observes notifications sent before a tracked property changes.
        public static let willSet = Options(rawValue: 1 << 0)

        /// Observes notifications sent after a tracked property changes.
        public static let didSet = Options(rawValue: 1 << 1)

        /// Observes the deinitialization of a tracked registrar.
        @available(anyAppleOS 27.0, *)
        public static let `deinit` = Options(rawValue: 1 << 2)

        /// Creates observation options from a raw value.
        ///
        /// An empty set requests no notifications. A continuous observation
        /// still schedules its initial pass.
        ///
        /// - Parameter rawValue: The bit mask representing the selected event options.
        public init(rawValue: UInt8) {
            self.rawValue = rawValue
        }
    }
}

@available(anyAppleOS 27.0, *)
extension PortableObservationTracking.Options {
    var native: ObservationTracking.Options {
        var options = ObservationTracking.Options()
        if contains(.willSet) { options.insert(.willSet) }
        if contains(.didSet) { options.insert(.didSet) }
        if contains(.deinit) { options.insert(.deinit) }
        return options
    }
}
