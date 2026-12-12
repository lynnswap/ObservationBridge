# ObservationBridge

ObservationBridge uses Swift's `withContinuousObservation(options:apply:)` on
OS 27 and later. On earlier systems it backports `.willSet` and `.didSet` using
private Observation APIs through ABIBridge. The `.deinit` option requires OS 27.

## Requirements

- Swift 6.4+ on arm64 or arm64e
- iOS 18.4+, Mac Catalyst 18.4+, macOS 15.4+, tvOS 18.4+, watchOS 27+, or visionOS 2.4+

## Installation

Add `https://github.com/lynnswap/ObservationBridge.git` as a Swift Package
Manager dependency and select the `ObservationBridge` product for your target.

## Quick start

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

On earlier systems the first observation prepares the private APIs it needs
on a worker. You can warm them up with
`try await PortableObservationTracking.prepare()`. Check `observation?.error`
if an observation stops because preparation or tracking failed.

## Documentation

See [DocC](https://lynnswap.github.io/ObservationBridge/documentation/observationbridge/)
for API reference and detailed guides:

- [Continuous observation, event timing, and key-path matching](https://lynnswap.github.io/ObservationBridge/documentation/observationbridge/continuousobservation)
- [Testing observation delivery](https://lynnswap.github.io/ObservationBridge/documentation/observationbridge/testingobservation)
- [Migration](https://lynnswap.github.io/ObservationBridge/documentation/observationbridge/migration)
