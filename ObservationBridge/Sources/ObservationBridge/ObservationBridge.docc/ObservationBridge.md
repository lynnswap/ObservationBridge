# ``ObservationBridge``

Track the next change to observable properties or observe them continuously.

## Overview

Use ``withPortableObservationTracking(options:_:onChange:)`` to read a value
synchronously and get notified when a tracked property changes. With both
`.willSet` and `.didSet`, the handler runs before and after the write.
The function preserves the read's result and error types. It calls Swift's
`withObservationTracking(options:_:onChange:)` on OS 27 and later and links
directly to the Observation SPI on earlier systems.

Start a continuous observation with ``withPortableContinuousObservation(options:apply:)``
and read the observable properties you want to track in its callback. Retain the
returned ``PortableObservationTracking/Token`` for as long as you need updates.
Pass `.didSet` to observe changes after a mutation. The callback runs on its
inferred or explicitly specified actor.

Continuous observation uses Swift's `withContinuousObservation` on OS 27
and later and private Observation APIs through ABIBridge on earlier systems.
Both implementations schedule the first callback asynchronously. On earlier
systems, you can call
``PortableObservationTracking/prepare()`` to warm up the runtime.

ObservationBridge requires Swift 6.4 or later and supports iOS 18.4+, Mac Catalyst
18.4+, macOS 15.4+, tvOS 18.4+, watchOS 27+, and visionOS 2.4+. Add
`https://github.com/lynnswap/ObservationBridge.git` as a Swift Package Manager
dependency and select the `ObservationBridge` product for your target.

See <doc:ContinuousObservation> for callback timing, event options, and key-path
matching, and <doc:TestingObservation> for synchronizing tests with rendered
values.

## Topics

### Guides

- <doc:ContinuousObservation>
- <doc:TestingObservation>
- <doc:Migration>

### One-shot tracking

- ``withPortableObservationTracking(options:_:onChange:)``

### Continuous observation

- ``PortableObservationTracking/prepare()``
- ``withPortableContinuousObservation(options:apply:)``
- ``PortableObservationTracking/Token``

### Options and events

- ``PortableObservationTracking``
- ``PortableObservationTracking/Options``
- ``PortableObservationTracking/Event``

### Tracking failures

- ``PortableObservationTracking/Error``
- ``PortableObservationTracking/Token/error``

### Testing observation delivery

- ``ObservedValues``
