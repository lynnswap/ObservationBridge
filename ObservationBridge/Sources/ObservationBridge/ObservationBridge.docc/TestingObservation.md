# Testing observation delivery

Wait for values rendered by an observation callback in tests.

Use `values` in tests to record a sample after each observation callback
finishes. Run the callback and the mutations on the same actor. Wait for
the first sample before changing the model so the initial pass has time to
register its reads.

Sampling runs asynchronously. A slow sampler can see a later render if the
model changes again before it reads the view. To check each intermediate
value, wait for its sample before making the next change.

```swift
struct RenderedState: Sendable, Equatable {
    var title: String?
    var canSave: Bool
}

let token = withPortableContinuousObservation(options: .didSet) { _ in
    titleLabel.text = model.title
    saveButton.isEnabled = model.canSave
}

let rendered = await token.values {
    RenderedState(
        title: titleLabel.text,
        canSave: saveButton.isEnabled
    )
}

try #require(await rendered.waitUntil { _ in true } != nil)
model.title = "Draft"
model.canSave = true

#expect(await rendered.waitUntilValue(
    RenderedState(title: "Draft", canSave: true)
))
token.cancel()
```

Sample small `Sendable` values that describe rendered output, such as label
text, enabled state, selected identifiers, row counts, accessibility values, or
presentation state.

Keep the observation token alive while recording samples. Calling
`ObservedValues.cancel()` detaches that recorder's sampler. Cancel the token to
stop observation delivery as well. Recorders finish after any pending callback
and its sample complete. Previously recorded values remain available
after the recorder finishes or is cancelled.

`values { ... }` returns an `ObservedValues<Value>` recorder. It exposes
`latestValue`, `snapshot()`, `waitUntilValue(_:timeout:)`,
`waitUntil(timeout:_:)`, `cancel()`, and `isActive`. The timeout arguments are
test guards only; they do not change observation delivery.
