# Continuous Observation Compatibility Investigation

ObservationBridge uses the native continuous API on OS 27 and later. Earlier
systems use the private `withObservationTracking` overloads for `.willSet`,
`.didSet`, or both. Those overloads lack a registrar deinitialization callback,
so the `.deinit` option requires OS 27.

## Investigation Scope

The behavior below was verified on June 13, 2026 with:

- Xcode 27 beta toolchain
- Swift 6.4
- iOS 27.0 Simulator
- native `Observation.withContinuousObservation`

The Swift source inspected was the Swift repository at commit `626f109a461`.
The relevant files are:

- `stdlib/public/Observation/Sources/Observation/ContinuousObservation.swift`
- `stdlib/public/Observation/Sources/Observation/ObservationTracking.swift`

## Initial Pass

Both APIs schedule the initial pass on the callback's actor. On the same
actor, a write before the caller yields changes what the initial pass reads.
Only properties read by that pass can trigger the next callback. Releasing
the token before the pass starts can prevent delivery altogether.

## Native Continuous Observation Model

Native continuous observation stores at most one pending mutation event. A
registrar callback writes an event into `ContinuousObservation.State.event`,
marks the state dirty, and resumes the runner. The runner then invokes `apply`
inside `withObservationTracking(options:)`. Replacement tracking is installed
only after `apply` returns.

```mermaid
sequenceDiagram
    participant Model
    participant Tracking
    participant State
    participant Runner
    participant Apply
    participant NextTracking

    Model->>Tracking: mutation
    Tracking->>State: store event
    State->>State: mark dirty
    State-->>Runner: resume
    Tracking->>Tracking: cancel one-shot tracking
    Runner->>Apply: invoke apply
    Apply->>Model: read latest values
    Runner->>NextTracking: install replacement tracking
```

The important rules are:

- Mutation callbacks are coalesced through one stored event slot.
- The callback reads the latest observable values at delivery time.
- `event.matches(_:)` compares against the stored event's triggering key path.
- Mutations performed inside `apply` are not delivered by the current tracking.

```mermaid
flowchart TD
    A["First callback"] --> B["Store first event"]
    C["Later callback before resume"] --> D["Store later event"]
    B --> E["Runner resumes"]
    D --> E
    E --> F["Apply receives stored event"]
    F --> G["Install new tracking after apply"]
```

## Mutation Event Semantics

### Single `.didSet`

For one mutation of `value`, native continuous observation delivers one mutation
pass.

```text
initial: value=0 secondary=0 matches(value)=false matches(secondary)=false
didSet:  value=1 secondary=0 matches(value)=true  matches(secondary)=false
```

### Single `.willSet`

Native continuous observation delivers a `.willSet` event, but the callback runs
after the mutation has completed, so reads see the new value.

```text
initial: value=0 secondary=0 matches(value)=false matches(secondary)=false
willSet: value=1 secondary=0 matches(value)=true  matches(secondary)=false
```

ObservationBridge delivers `.willSet` with the same post-mutation read behavior.

### `[.willSet, .didSet]`

Native one-shot `withObservationTracking(options:)` can invoke both will-set and
did-set callbacks for one mutation. Native `withContinuousObservation` exposes a
single stored event to the continuous callback. In the observed iOS 27 behavior,
did-set wins for a normal mutation on the same actor. If the actor resumes
between notifications, the runner can deliver the will-set event first.

```text
initial: value=0 secondary=0 matches(value)=false matches(secondary)=false
didSet:  value=1 secondary=0 matches(value)=true  matches(secondary)=false
```

ObservationBridge follows the native continuous callback cadence, not the
lower-level one-shot SPI cadence.

## Synchronous Consecutive Mutations

For consecutive synchronous mutations:

```swift
model.value = 1
model.secondary = 2
```

Native continuous observation delivers one mutation pass. The pass reads the
latest values, while `matches(_:)` reports the stored event's trigger.

```text
native .didSet:
initial: value=0 secondary=0 matches(value)=false matches(secondary)=false
didSet:  value=1 secondary=2 matches(value)=true  matches(secondary)=false

native .willSet:
initial: value=0 secondary=0 matches(value)=false matches(secondary)=false
willSet: value=1 secondary=2 matches(value)=true  matches(secondary)=false
```

For `[.willSet, .didSet]`, the observed native continuous result is also one
mutation pass:

```text
initial: value=0 secondary=0 matches(value)=false matches(secondary)=false
didSet:  value=1 secondary=2 matches(value)=true  matches(secondary)=false
```

ObservationBridge coalesces synchronous consecutive mutations into the native
continuous event shape.

## Callback-Internal Mutations

Mutations performed inside the observation callback are not delivered by native
continuous observation.

```swift
withContinuousObservation(options: .didSet) { event in
    _ = model.value
    _ = model.secondary

    if event.kind == .didSet, model.value == 1 {
        model.value = 2
        model.secondary = 3
    }
}
```

Observed native result:

```text
initial: value=0 secondary=0
didSet:  value=1 secondary=0 matches(value)=true
```

ObservationBridge does not keep previous tracking armed through the callback
body in a way that makes callback-internal mutations produce another pass.

## Event Cancellation

Native `ObservationTracking.Event.cancel()` cancels both the event tracking and
the continuous observation state. Calling `event.cancel()` in a mutation pass
stops later deliveries.

Observed native result:

```text
initial: value=0
didSet:  value=1  // event.cancel() called here
// later value=2 mutation is not delivered
```

ObservationBridge mutation events cancel the portable continuous observation
when `event.cancel()` is invoked.

## Token cancellation

Cancelling the token ends the wait for a new change. If a change has already
resumed the runner, it can still deliver the pending event. An empty option
set keeps the callback alive until cancellation even though it receives only
the initial event.
