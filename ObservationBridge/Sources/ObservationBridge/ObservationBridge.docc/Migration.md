# Migration

Update existing integrations when upgrading ObservationBridge.

Use the notes for the version you are upgrading to.

## v0.17.0

- Continuous observation once again runs the initial callback and registers
  its reads before returning on the caller's actor. Remove duplicate initial
  renders. A callback isolated to another actor starts there asynchronously.
- Omit `options` for `.didSet`. A token can be copied, stored in a collection,
  and cancelled repeatedly. Call `cancel()` on any copy to stop all copies.
- Mutation tracking now resolves private Observation APIs synchronously on
  all OS versions. Use `try await PortableObservationTracking.prepare()` to
  warm up the runtime before the first observation. One-shot tracking is
  unchanged.

## v0.16.0

ObservationBridge now requires Swift 6.4 and watchOS 27 for ABIBridge 0.21.
Other deployment targets are unchanged.

- `withPortableObservationTracking(options:_:onChange:)` now returns a
  `TrackingResult`. Check `result.error` for tracking failures and read
  `result.value` for the value. The read preserves its original error type.
  If the value is noncopyable, check the error before consuming the value.
  Consuming or discarding the result keeps tracking active, but you can no
  longer inspect failures that occur during delivery.
- Pass `options: .didSet` where you previously omitted `options`. The start
  function now takes only `options` and `apply`. Swift infers isolation from
  the callback.
- `PortableObservationTracking.Token` is noncopyable. Give each token one
  owner. Replace `observation?.cancel()` on a stored optional with
  `observation = nil`. For a local token, call `token.cancel()` at the last
  use or let the token go out of scope. Read `token.error` and attach
  `token.values` before consuming the token.
- To store several observations in a collection that requires copyable
  elements, store a reference to each owner and keep its token on that owner.
- Keep the token alive for the scheduled initial pass, including when passing
  `options: []`. Cancelling or discarding the token immediately can prevent
  the callback from running. Empty options keep the callback alive until
  cancellation.
- If setup needs to render synchronously, render the current value before
  starting observation. Read it again in the callback to track future changes.
- In tests, wait for the first sample before mutating the model. See
  <doc:TestingObservation>.
- A change that has already woken the runner can produce one last pass after
  cancellation. Check that the observed model is still current before updating
  a reused view.
- On OS 27 and later, `matches(_:)` uses the native event, and you can request
  `.deinit` notifications. Earlier systems support `.willSet` and `.didSet`.
- Preparation is optional. `PortableObservationTracking.Error.notPrepared`
  has been removed. A lookup failure triggers an assertion in debug builds.
  In release builds, continuous observation can fail asynchronously, so
  check `token.error` when observation ends. See <doc:ContinuousObservation>.

## v0.12.0

These notes apply when upgrading from `v0.11.x` or earlier to `v0.12.0`.

- `ObservationOptions` has been renamed to
  `PortableObservationTracking.Options`.
- `ObservationEvent` has been renamed to `PortableObservationTracking.Event`.
- `PortableObservationToken` has been renamed to
  `PortableObservationTracking.Token`.
- `ObservationScope` and `.observe(model)` have been removed from the public
  API. Use `withPortableContinuousObservation(options:apply:)` and keep the
  returned `PortableObservationTracking.Token` alive.
- The callback now matches Swift's `withContinuousObservation` shape. Read
  observable values directly from the callback body instead of receiving a
  `model` argument.
- Explicit actor override is not part of the public API. Call
  `withPortableContinuousObservation` from the actor context that should own the
  callback.
- `ObservationDelivery` has been replaced by `PortableObservationTracking.Token`.
  Attach test samplers with `token.values { ... }`.

```swift
let token = withPortableContinuousObservation(options: .didSet) { event in
    titleLabel.text = model.title

    let rows = model.rows
    if event.kind == .initial || event.matches(\Model.rows) {
        applySnapshot(rows)
    }
}
```

## v0.9.0

These notes apply when upgrading from `v0.8.x` or earlier to `v0.9.0`.

- Start observations with `withPortableContinuousObservation`. Replace
  `model.observe(...).store(in: observations)` with a retained
  `PortableObservationTracking.Token`.
- Read observed values inside the callback instead of passing key paths to
  `observe`.
- `ObservationRegistration` and `.store(in:)` have been removed without a
  compatibility shim.

```swift
model.observe(\.count) { value in
    countLabel.text = "\(value)"
}
.store(in: observations)
```

After:

```swift
private var countObservation: PortableObservationTracking.Token?

func bindCount() {
    countObservation = withPortableContinuousObservation(options: .didSet) { _ in
        countLabel.text = "\(model.count)"
    }
}

func unbindCount() {
    countObservation = nil
}
```

- `observeTask` has been removed without a compatibility shim. For async work,
  start a `Task` from the observation callback after copying the values you need.
  Keep any ordering, cancellation, backpressure, debounce, or throttle policy in
  the owner that starts that task.

```swift
private var countObservation: PortableObservationTracking.Token?

func bindCountTracking() {
    countObservation = withPortableContinuousObservation(options: .didSet) { _ in
        let count = model.count
        Task {
            await analytics.trackCount(count)
        }
    }
}

func unbindCount() {
    countObservation = nil
}
```

- `id:`, `ObservationScope.update(_:)`, and `ObservationScope.cancel(id:)` have
  been removed. Keep and cancel the returned token before rebinding a dynamic
  observation.
- `PortableObservationTracking.Options` is now a portable event option set. Later event options
  follow `withContinuousObservation`; use `[]` for initial-only callbacks.
- `PortableObservationTracking.Event` is now noncopyable and borrowed by the callback. Save
  `event.kind` instead of storing the event itself.
- `PortableObservationTracking.Event.matches(_:)` filters the current pass by
  trigger key path when trigger details are available. The explicit `tracking:`
  observe overload has been removed: read the needed properties in the callback
  and use `matches(_:)` only to gate optional extra work for that pass.
