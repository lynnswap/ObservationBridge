# ObservationBridge

ObservationBridge backports Swift's one-shot and continuous observation APIs.
On OS 27 and later, both use the native implementation. Earlier systems support
`.willSet` and `.didSet` through private Observation APIs. The `.deinit` option
requires OS 27.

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
let initial = withPortableObservationTracking(options: [.willSet, .didSet]) {
    counter.count
} onChange: { event in
    print(event.kind)
}

print(initial)      // 0
counter.count = 1   // willSet, then didSet
counter.count = 2   // No further notifications
```

Call `event.cancel()` during `.willSet` to skip `.didSet`. If the read throws,
the function propagates that error without calling `onChange`. On earlier
systems, one-shot tracking links directly to Swift's Observation SPI and
requires no preparation.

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

The first callback runs asynchronously on the callback's actor. Changes made
before that pass are reflected in its initial reads. If your view needs content
before `bindModel()` returns, render the current state explicitly.

Set `observation = nil` to stop observing. A change that already woke the
observer may still produce one last callback.

On earlier systems the first continuous observation uses ABIBridge to prepare
the private APIs on a worker. You can warm them up with
`try await PortableObservationTracking.prepare()`. Check `observation?.error`
if an observation stops because preparation or tracking failed.

## Documentation

See [DocC](https://lynnswap.github.io/ObservationBridge/documentation/observationbridge/)
for API reference and detailed guides:

- [Continuous observation, event timing, and key-path matching](https://lynnswap.github.io/ObservationBridge/documentation/observationbridge/continuousobservation)
- [Testing observation delivery](https://lynnswap.github.io/ObservationBridge/documentation/observationbridge/testingobservation)
- [Migration](https://lynnswap.github.io/ObservationBridge/documentation/observationbridge/migration)
