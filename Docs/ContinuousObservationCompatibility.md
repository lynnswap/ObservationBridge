# Continuous Observation Compatibility Investigation

ObservationBridge uses private Observation overloads through ABIBridge to
register mutations synchronously and capture the exact triggering key path.
On OS 27 and later, native one-shot tracking also supplies `.deinit` events.
For actor-isolated callbacks, Swift's native continuous observation handles
the first pending change and tracks subsequent reads. The first native pass
delivers the pending event so the client sees only one initial callback.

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

The native API schedules the first callback asynchronously. The portable
API registers its reads synchronously on the caller's actor. A write before
the caller yields can therefore trigger a second pass. A callback explicitly
isolated to a different actor starts asynchronously on that actor.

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
- Replacement tracking covers properties read by `apply` once the callback returns.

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
The previous registration stays active until did-set. A write to another
tracked property inside that will-set callback can trigger another pass.

```text
initial: value=0 secondary=0 matches(value)=false matches(secondary)=false
didSet:  value=1 secondary=0 matches(value)=true  matches(secondary)=false
```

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

With `.didSet` alone, writes inside the callback below do not trigger
another pass. The previous registration has ended and the next one starts
after the callback returns.

```swift
let token = withContinuousObservation(options: .didSet) { event in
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
