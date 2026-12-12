# ObservationBridge

ObservationBridge supports one-shot and continuous observation. Continuous
observation runs its first pass synchronously on the caller's actor and uses
ABIBridge for initial mutation tracking on all systems. On OS 27 and later,
Swift handles further updates for actor-isolated callbacks.
One-shot tracking uses the native API on OS 27 and later. Both APIs support
`.deinit` on OS 27 and later.

If ABIBridge can't resolve a required Observation symbol, debug builds stop
at an assertion. In release builds, check `result.error` for one-shot tracking
or `token.error` for continuous observation. Explicit preparation reports
lookup failures by throwing.

## Requirements

- Swift 6.4+ on arm64 or arm64e
- iOS 18.4+, Mac Catalyst 18.4+, macOS 15.4+, tvOS 18.4+, watchOS 27+, or visionOS 2.4+

## Installation

Add `https://github.com/lynnswap/ObservationBridge.git` as a Swift Package
Manager dependency and select the `ObservationBridge` product for your target.

## Quick start

### Track the next change

Use `withPortableObservationTracking` to return the current value and receive
a synchronous notification when a property you read changes.

```swift
import Observation
import ObservationBridge

@Observable
final class Counter {
    var count = 0
}

let counter = Counter()
let result = withPortableObservationTracking(options: [.willSet, .didSet]) {
    counter.count
} onChange: { event in
    print(event.kind)
}

print(result.value)   // 0
counter.count = 1     // willSet, then didSet
counter.count = 2     // No further notifications
if let error = result.error {
    print("Observation failed: \(error)")
}
```

Discarding the result leaves tracking active. Call `event.cancel()` during
`.willSet` to skip `.didSet`. Only the read itself can throw. If it does,
the function propagates its error without calling `onChange`.

In release builds, the read runs once even if tracking setup fails.
Use `result.value` for the value and `result.error` for the first tracking
failure. The error can also appear later when matching a key path or
cancelling the observation.

On earlier systems, one-shot tracking resolves private APIs synchronously.
To move the initial lookup off the calling thread, call
`try await PortableObservationTracking.prepare()` in advance.

### Observe continuously

Call `bindModel()` when the view is ready. Read observable properties in the
callback and retain the returned token for as long as you need updates.

```swift
import Observation
import ObservationBridge
import UIKit

@Observable
@MainActor
final class Counter {
    var count = 0
}

@MainActor
final class CounterViewController: UIViewController {
    let model = Counter()
    private var observation: PortableObservationTracking.Token?

    func bindModel() {
        observation = withPortableContinuousObservation(options: .didSet) { [weak self] _ in
            guard let self else { return }
            navigationItem.title = "Count: \(model.count)"
        }
    }
}
```

The first callback renders the title and registers its reads before
`bindModel()` returns. You can omit `options: .didSet`. If a callback explicitly
requests a different actor, its first pass runs asynchronously on that actor.

Call `observation?.cancel()` to stop all copies of the token, or release the
last copy. A pending change can still produce one final callback.

The first mutation observation can block while resolving private APIs.
Call `try await PortableObservationTracking.prepare()` in advance to warm up
the runtime. Check `observation?.error` if tracking stops unexpectedly.

## Documentation

See [DocC](https://lynnswap.github.io/ObservationBridge/documentation/observationbridge/)
for API reference and detailed guides:

- [Continuous observation, event timing, and key-path matching](https://lynnswap.github.io/ObservationBridge/documentation/observationbridge/continuousobservation)
- [Testing observation delivery](https://lynnswap.github.io/ObservationBridge/documentation/observationbridge/testingobservation)
- [Migration](https://lynnswap.github.io/ObservationBridge/documentation/observationbridge/migration)
