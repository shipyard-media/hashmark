# Checks to run on a Mac

GitHub doesn't build or test pull requests: its Mac runners were a bottleneck, so the checks run on
a Mac. Run these from the branch before merging. They need Xcode 27.2. The workflow they came from,
with its screenshot checks and hang diagnostics, is `.github/workflows/ci.yml` at `f91fccc`:
`git show f91fccc:.github/workflows/ci.yml`.

Nothing is retried: each test runs once, and a failure is a failure.

## Mac

```sh
xcodebuild test -project Hashmark.xcodeproj -scheme Hashmark \
  -destination 'platform=macOS' -derivedDataPath build/DerivedData \
  -only-testing:HashmarkTests

xcodebuild build -project Hashmark.xcodeproj -scheme Hashmark -configuration Direct \
  -destination 'generic/platform=macOS' -derivedDataPath build/DerivedData
```

`HashmarkTests` includes the end-to-end tests (real windows), the Quick Look tests and
`OpenPerformanceTests`, whose 250 ms limits the hosted runners couldn't meet. If a run hangs,
`scripts/ci-hang-sample.sh xcodebuild test …` samples the test host and stops it.

`HashmarkUITests` and the accessibility audits need Automation Mode and Accessibility permission, so
run them with someone at the Mac.

## iPhone and iPad

```sh
xcodebuild test -project Hashmark.xcodeproj -scheme HashmarkiOS \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.2' -derivedDataPath build/DerivedData \
  -only-testing:HashmarkiOSTests

xcodebuild test -project Hashmark.xcodeproj -scheme HashmarkiOS \
  -destination 'platform=iOS Simulator,id=<iPad simulator>' -derivedDataPath build/DerivedData \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 240 -maximum-test-execution-time-allowance 360 \
  -only-testing:HashmarkiOSUITests/EditorUITests \
  -only-testing:HashmarkiOSUITests/RelaunchRestoreUITests \
  -only-testing:HashmarkiOSUITests/IPadEditorEndToEndTests \
  -only-testing:HashmarkiOSUITests/IPadEditorScreenshotTests \
  -only-testing:HashmarkiOSUITests/LandscapeUITests
```

`<iPad simulator>` is the identifier of an iPad on the iOS 27.2 runtime, from `xcrun simctl list devices available`.
