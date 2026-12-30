# Contributing to wBlock

Thank you for your interest in contributing to wBlock! We welcome pull requests for changes to the macOS/iOS/iPadOS/visionOS apps, the Safari extensions (in `extension-src/`), the Rust filter engine (in `Packages/wblock-engine/`), as well as various scripts and documentation. If you are considering a more involved change or addition of a new feature, please consider first opening an issue describing your idea so that we can discuss the best way to approach it before you write a lot of code.

If you would like to file a bug, request a feature, or suggest a performance improvement, please use the appropriate issue template. If you would like to report a security vulnerability, please follow the instructions in [SECURITY.md](SECURITY.md) instead of filing a public issue.

## License

By submitting a pull request to this project you agree to license your changes under the same license that wBlock is under (GPL-3.0, see the [LICENSE](LICENSE) file) and you also give the maintainer of wBlock permission to distribute your changes via the Apple App Store.

## Development workflow

wBlock shares the majority of its app code across its supported platforms (macOS, iOS, iPadOS, and visionOS), so you will want to be cognizant of all platforms that will be affected by your change. The Rust filter engine (in `Packages/wblock-engine/`) is compiled into the `WBE.xcframework` and the JavaScript for the Safari extension lives in `extension-src/`. You will want to run the JavaScript and native regression test suites (with `scripts/run-ci-tests.sh`) before opening a PR. CI will also attempt to build the Release targets for both macOS and iOS Simulator and will fail if any of your code uses APIs that are newer than the deployment target of the respective target without being guarded with an availability conditional.

```sh
# Run JavaScript regressions
bash scripts/run-ci-tests.sh --javascript

# Build WBE.xcframework and run native regressions
bash scripts/run-ci-tests.sh --native

# Build unsigned Release targets for macOS and iOS Simulator
xcodebuild -project wBlock.xcodeproj -scheme wBlock -configuration Release -destination 'generic/platform=macOS' -derivedDataPath /tmp/wblock-dd ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build
xcodebuild -project wBlock.xcodeproj -scheme wBlock -configuration Release -destination 'generic/platform=iOS Simulator' -derivedDataPath /tmp/wblock-dd ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build
```

## Pull requests

Please adhere to these guidelines when you submit pull requests to us. Each pull request should implement a single change. Please also describe how you have tested this change (e.g. on a device, in the simulator, from the command line).

Please write all UI text and documentation in plain American English, with no em dashes in prose and no colons after labels.

Please ensure that no secrets are committed or posted to this repository (e.g. tokens, ip addresses, unredacted logs, etc.).

If an AI model or coding agent assisted you in writing your PR, issue or comment, please add a small footer at the bottom of your contribution indicating the model used. For example: 'Generated with <model name>'. If you are using an automated coding agent to open PRs, file issues or commit to this repo, you are required to include this footer in the description of every PR you open, issue you file and commit message you write.
