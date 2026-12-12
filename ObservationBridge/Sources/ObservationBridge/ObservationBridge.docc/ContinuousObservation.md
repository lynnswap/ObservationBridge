# Continuous observation

Track observable values and choose which changes trigger your callback.

Create an observation with `withPortableContinuousObservation(options:apply:_:)`.
Swift infers the callback's isolation as it does for the native
`withContinuousObservation`. In a custom actor, capture the isolated actor
when the callback needs to run on it. The returned `PortableObservationTracking.Token`
keeps the observation alive.

Continuous observation registers mutations through ABIBridge on every OS.
On OS 27 and later, Swift's native API supplies deinitialization events.
After the first change, actor-isolated callbacks use native continuous
observation for subsequent updates.

```swift
import ObservationBridge

private var observation: PortableObservationTracking.Token?

func bindModel() {
    observation = withPortableContinuousObservation(options: .didSet) { [weak self] event in
        guard let self else { return }

        titleLabel.text = model.title
        countLabel.text = "\(model.count)"
        saveButton.isEnabled = model.canSave
        // matches only filters the current pass. Read rows outside the branch
        // so row changes continue to trigger future passes.
        _ = model.rows

        if event.kind == .initial || event.matches(\Model.rows) {
            applySnapshot(
                model.rows,
                animatingDifferences: event.kind != .initial
            )
        }
    }
}

func unbindModel() {
    observation = nil
}
```

Read the observable values that should keep triggering the callback on every
pass. Use `matches(_:)` to decide whether to perform additional work for a
changed key path, not as the only guard for correctness.

## Events

The first pass runs before the function returns on the caller's actor.
A write immediately after registration can trigger the next pass. If the
callback explicitly requests another actor, the first pass starts on that
actor asynchronously.

You can read non-Sendable values isolated to the callback's actor. When
recording samples, return a Sendable value such as the text of a label.

For the native behavior used as the compatibility reference, see
[Continuous Observation Compatibility Investigation](https://github.com/lynnswap/ObservationBridge/blob/main/Docs/ContinuousObservationCompatibility.md).

Do not return from `.initial` before reading the values you want to keep
tracking:

```swift
let token = withPortableContinuousObservation(options: .didSet) { event in
    let title = model.title
    let rows = model.rows

    guard event.kind != .initial else {
        return
    }

    titleLabel.text = title

    if event.matches(\Model.rows) {
        applySnapshot(rows)
    }
}
```

Choose the events that trigger later passes with
`PortableObservationTracking.Options`. The default is `.didSet`.

| Option | When the runner wakes |
| --- | --- |
| `[]` | Only the initial pass runs. |
| `.willSet` | A tracked property is about to change. The callback may already see the new value. |
| `.didSet` | A tracked property has changed. |
| `.deinit` | A tracked registrar has been deinitialized. Requires OS 27 or later. |

The runner keeps one pending event. With `[.willSet, .didSet]`, a synchronous
mutation on the callback's actor normally produces one `.didSet` pass.
If the actor resumes between notifications, it can observe `.willSet` as well.

Do not store `PortableObservationTracking.Event`. Save `event.kind` if later code needs the
reason for the pass.

Token copies share the same observation. Calling `cancel()` on any copy
stops observation for all copies. You can call it more than once and still
inspect `isActive` or `error`. Releasing the last copy also stops observation.

Call `event.cancel()` inside a callback to stop tracking. A change that has
already woken the runner can produce one last callback after cancellation.

`event.matches(_:)` compares the triggering key path exactly. For instance,
two synchronous mutations can produce a single callback that sees both new
values but matches only the property that triggered the pass. Initial and
deinitialization events have no triggering key path.

## Failures

Registration resolves the required mutation tracking entry points
synchronously. An empty option set requires no lookup. You can call
`try await PortableObservationTracking.prepare()` to prepare all three
mutation combinations on a worker ahead of time.

If lookup fails, debug builds stop at an assertion during either explicit
preparation or automatic setup. In release builds, `prepare()` throws the
lookup error and automatic setup reports it through `token.error`.

When setup or tracking reports an error, the observation stops, its recorders
finish, and `token.error` contains the first failure. Normal cancellation
leaves it unset.
