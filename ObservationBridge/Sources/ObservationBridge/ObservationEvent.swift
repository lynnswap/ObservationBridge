import Observation

extension PortableObservationTracking {
    /// Information about a single portable observation pass.
    ///
    /// The callback borrows this noncopyable value. Save ``kind`` if later code
    /// needs the reason for the pass, and use ``matches(_:)`` to filter optional
    /// work within the current pass.
    public struct Event: ~Copyable {
        /// The reason the observation callback is running.
        public struct Kind: Sendable, Equatable, Hashable, CustomStringConvertible {
            private enum RawValue: UInt8, Sendable {
                case initial
                case willSet
                case didSet
                case `deinit`
            }

            private let rawValue: RawValue

            /// The initial tracking pass.
            public static var initial: Kind {
                Kind(rawValue: .initial)
            }

            /// A pass triggered by a will-set event.
            ///
            /// One-shot tracking calls the handler before the write. A continuous
            /// callback can run later and read the new value.
            public static var willSet: Kind {
                Kind(rawValue: .willSet)
            }

            /// A pass after observed state changed.
            public static var didSet: Kind {
                Kind(rawValue: .didSet)
            }

            /// A pass triggered by the deinitialization of a tracked registrar.
            @available(anyAppleOS 27.0, *)
            public static var `deinit`: Kind {
                Kind(rawValue: .deinit)
            }

            /// The name of this event kind.
            public var description: String {
                switch rawValue {
                case .initial:
                    "initial"
                case .willSet:
                    "willSet"
                case .didSet:
                    "didSet"
                case .deinit:
                    "deinit"
                }
            }

            private init(rawValue: RawValue) {
                self.rawValue = rawValue
            }
        }

        /// The reason the observation callback is running.
        public let kind: Kind

        @safe
        private enum Source {
            case backport(AnyKeyPath?, ObservationScopeSlot)
            case tracking(ObservationRuntime.Change, OneShotTracking)
            case native(UnsafeRawPointer, ObservationDelivery?)
        }

        private let source: Source

        init(kind: Kind, keyPath: AnyKeyPath?, slot: ObservationScopeSlot) {
            self.kind = kind
            source = .backport(keyPath, slot)
        }

        init(change: ObservationRuntime.Change, tracking: OneShotTracking) {
            kind = change.kind
            source = .tracking(change, tracking)
        }

        @available(anyAppleOS 27.0, *)
        private init(kind: Kind, native: UnsafePointer<ObservationTracking.Event>, delivery: ObservationDelivery?) {
            self.kind = kind
            source = unsafe .native(UnsafeRawPointer(native), delivery)
        }

        @available(anyAppleOS 27.0, *)
        static func deliver(
            _ event: borrowing ObservationTracking.Event,
            delivery: ObservationDelivery? = nil,
            to callback: (borrowing Event) -> Void
        ) {
            let kind: Kind
            switch event.kind {
            case .initial: kind = .initial
            case .willSet: kind = .willSet
            case .didSet: kind = .didSet
            case .deinit: kind = .deinit
            default: return
            }

            // The native type is unavailable on older OSes. The borrowed, noncopyable
            // wrapper keeps this type-erased pointer inside the native callback.
            withUnsafePointer(to: event) { pointer in
                unsafe callback(Event(kind: kind, native: pointer, delivery: delivery))
            }
        }

        /// Returns whether the key path triggered this pass.
        ///
        /// The comparison is exact and has no instance identity. For continuous
        /// observation, read the properties you want to track on every pass.
        public func matches(_ keyPath: PartialKeyPath<some Observable>) -> Bool {
            switch source {
            case .backport(let changed, _):
                return changed == keyPath
            case .tracking(let change, let tracking):
                do {
                    return try change.changedKeyPath() == keyPath
                } catch {
                    tracking.fail(change.cancelAfterFailure(error))
                    return false
                }
            case .native(let pointer, _):
                if #available(anyAppleOS 27.0, *) {
                    return unsafe pointer.assumingMemoryBound(to: ObservationTracking.Event.self).pointee.matches(keyPath)
                }
                return false
            }
        }

        /// Cancels the tracking associated with this event.
        ///
        /// During one-shot tracking, cancelling a will-set event also suppresses
        /// its did-set notification. During continuous observation, this stops
        /// the observation.
        public func cancel() {
            switch source {
            case .backport(_, let slot):
                slot.cancel()
            case .tracking(let change, let tracking):
                tracking.cancel(change)
            case .native(let pointer, let delivery):
                if #available(anyAppleOS 27.0, *) {
                    unsafe pointer.assumingMemoryBound(to: ObservationTracking.Event.self).pointee.cancel()
                    delivery?.cancel()
                }
            }
        }
    }
}
