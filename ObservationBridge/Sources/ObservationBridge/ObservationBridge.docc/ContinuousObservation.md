# Continuous observation

Track observable values and choose which changes trigger your callback.

Create an observation with `withPortableContinuousObservation(options:apply:)`.
Swift infers the callback's isolation as it does for the native
`withContinuousObservation`. In a custom actor, capture the isolated actor
when the callback needs to run on it. The returned `PortableObservationTracking.Token`
keeps the observation alive.

OS 27 and later use Swift's `withContinuousObservation` directly. Earlier
systems use private Observation APIs through ABIBridge.

```swift
import ObservationBridge

private var observation: PortableObservationTracking.Token?

func bindModel() {
    observation = withPortableContinuousObservation { [weak self] event in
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

deinit {
    observation?.cancel()
}
```

Read the observable values that should keep triggering the callback on every
pass. Use `matches(_:)` to decide whether to perform additional work for a
changed key path, not as the only guard for correctness.

## Events

The initial pass runs asynchronously. On the same actor, the callback runs
after the caller yields. Changes made before that pass appear in its reads
and do not trigger separate callbacks. Keep the token alive even if you only
want the initial pass.

For the native behavior used as the compatibility reference, see
[Continuous Observation Compatibility Investigation](https://github.com/lynnswap/ObservationBridge/blob/main/Docs/ContinuousObservationCompatibility.md).

Do not return from `.initial` before reading the values you want to keep
tracking:

```swift
let token = withPortableContinuousObservation { event in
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

Call `PortableObservationTracking.Token.cancel()` to stop an observation. Token
copies share the same observation; cancelling any copy stops it. The observation
also stops when the last token copy is released.

`event.cancel()` stops the observation from inside the callback. Cancelling
the token before the initial pass starts can suppress it. If a change has
already woken the runner, the callback can run once more after cancellation.

`event.matches(_:)` compares the triggering key path exactly. For instance,
two synchronous mutations can produce a single callback that sees both new
values but matches only the property that triggered the pass. Initial and
deinitialization events have no triggering key path.

## Failures

On earlier systems, each observation prepares the private entry points it needs
on a worker. An empty option set requires no lookup. You can call
`try await PortableObservationTracking.prepare()` to prepare all three mutation
combinations ahead of time. It throws on lookup failure. On OS 27 and later it
returns immediately.

The start call returns a token before asynchronous setup completes. If setup
or tracking fails, the observation stops, its recorders finish, and
`token.error` contains the first failure. Normal cancellation leaves it unset.
