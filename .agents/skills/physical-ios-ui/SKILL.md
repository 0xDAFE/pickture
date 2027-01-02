---
name: physical-ios-ui
description: Verify Pickture UI interactions and capture screenshots on physical iPhones and iPads with Xcode MCP and XCTest, including iOS and iPadOS 17.
---

# Physical device UI checks

Run `xcrun devicectl list devices`. If CoreDeviceService is inaccessible in the sandbox, request elevated access for the device command. Match the requested physical device to an eligible Xcode destination. Never silently substitute another device or simulator.

For launch alone, set UDID from the listing and run `xcrun devicectl device process launch --device "$UDID" de.gibibyte.Pickture`. Use XCTest for taps and screenshots. Direct devicectl screenshot capture was unsupported on the tested iPadOS 17.7.11 device. Xcode MCP's DeviceInteraction tools target simulators.

## Prepare the test

A UI test can install a debug build and relaunch the app. Prefer reversible interactions that preserve real library data.

Check XcodeListWindows against the intended checkout. If UI tests are disabled, prepare a temporary copy before opening it in Xcode to avoid cached plan settings and preserve the user's project. From the repository root run

```sh
work=$(mktemp -d)
cp -R Pickture "$work/"
```

In the copy under `$work/Pickture`, use the configuration verified on iPadOS 17.7.11.

- In `Pickture-NoUI.xctestplan`, set PicktureUITests to `"enabled": true` and `"parallelizable": false`. Set `preferredScreenCaptureFormat` to `"screenshots"` in defaultOptions.
- In `Pickture.xcodeproj/xcshareddata/xcschemes/Pickture.xcscheme`, set the PicktureUITests TestableReference to `skipped="NO"`.
- Use the existing development team for the app and UI test runner. If missing, check the user's signed checkout of the same app. Keep temporary signing changes in the copy.
- Instrument `PicktureUITests/PicktureUITests.swift` as needed. 

Inside the main-actor test, call this helper with distinct names after waiting for each expected UI state.

```swift
func capture(_ name: String) {
    let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    shot.name = name
    shot.lifetime = .keepAlways
    add(shot)
}
```

Open the prepared copy with `open -a Xcode "$work/Pickture/Pickture.xcodeproj"`. Refresh copied sources when testing subsequent edits.

## Run and verify

1. Select the correct tab via XcodeListWindows. Use XcodeListRunDestinations and XcodeSwitchRunDestination to select the physical device by display title.
2. Confirm the active plan and enabled identifier via GetTestList. Use RunSomeTests with target PicktureUITests and the specific identifier. If disabled, recheck both scheme and plan in the selected project.
3. If testmanagerd disconnects, check connection, lock state, capture settings and parallelization. Retry a reversible test once and inspect logs if it fails again.
4. Set `result` to the run's .xcresult path. If the MCP path lacks Info.plist, match the timestamp and project under `~/Library/Developer/Xcode/DerivedData/Pickture-*/Logs/Test/`. Copy the bundle to a writable temporary location if needed.

```sh
shots=$(mktemp -d)
xcrun xcresulttool export attachments --path "$result" --output-path "$shots"
```

Match the physical device and named captures to exported files via manifest.json. Inspect images with view_image and report observed states, test outcome and any gaps. Keep screenshots local unless sharing was requested. Restore any original destination or plan changed in the user's Xcode tab.
