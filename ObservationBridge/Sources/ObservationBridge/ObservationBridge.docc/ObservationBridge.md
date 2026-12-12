# ``ObservationBridge``

Track the next change to observable properties or observe them continuously.

## Overview

Use ``withPortableObservationTracking(options:_:onChange:)`` to read a value
synchronously and get notified when a tracked property changes. With both
`.willSet` and `.didSet`, the handler runs before and after the write.
The returned ``PortableObservationTracking/TrackingResult`` exposes the value
through `value` and any tracking failure through `error`. Only the read itself
can throw. You can discard the result and still receive notifications.

Start a continuous observation with ``withPortableContinuousObservation(options:apply:)``
and read the observable properties you want to track in its callback. Retain the
returned ``PortableObservationTracking/Token`` for as long as you need updates.
Pass `.didSet` to observe changes after a mutation. The callback runs on its
inferred or explicitly specified actor. The first callback runs asynchronously.

On OS 27 and later, both functions use Swift's native observation APIs.
Earlier systems resolve private Observation APIs through ABIBridge. One-shot
tracking performs lookup synchronously. Continuous observation prepares on
a worker. Call ``PortableObservationTracking/prepare()`` in advance to avoid
the initial lookup during a synchronous read.

If a required symbol is missing, debug builds stop at an assertion. In
release builds, one-shot tracking returns the read's value and records the
failure in `result.error`. Continuous observation stops and sets `token.error`.
An explicit call to `prepare()` throws the lookup error in release builds.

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
- ``PortableObservationTracking/TrackingResult``

### Continuous observation

- ``withPortableContinuousObservation(options:apply:)``
- ``PortableObservationTracking/Token``

### Options and events

- ``PortableObservationTracking``
- ``PortableObservationTracking/Options``
- ``PortableObservationTracking/Event``

### Preparation and tracking failures

- ``PortableObservationTracking/prepare()``
- ``PortableObservationTracking/Error``
- ``PortableObservationTracking/TrackingResult/error``
- ``PortableObservationTracking/Token/error``

### Testing observation delivery

- ``ObservedValues``
