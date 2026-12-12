## Test Commands

- Xcode 27 + iOS 27.0:

```sh
/usr/bin/xcodebuild -workspace ObservationBridge.xcworkspace -scheme ObservationBridgeTests -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.0' CODE_SIGNING_ALLOWED=NO test
```

- Xcode 27 + iOS 26.5:

```sh
/usr/bin/xcodebuild -workspace ObservationBridge.xcworkspace -scheme ObservationBridgeTests -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.5' CODE_SIGNING_ALLOWED=NO test
```

- Xcode 27 + watchOS 27.0:

```sh
/usr/bin/xcodebuild -workspace ObservationBridge.xcworkspace -scheme ObservationBridgeTests -destination 'platform=watchOS Simulator,name=Apple Watch Series 11 (42mm),OS=27.0' CODE_SIGNING_ALLOWED=NO test
```
