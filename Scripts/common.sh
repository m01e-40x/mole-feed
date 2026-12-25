# Shared build and test settings.
sdk="$(xcrun --sdk macosx --show-sdk-path)"
flags=(-sdk "$sdk" -target arm64-apple-macos14.4 -swift-version 5 -strict-concurrency=targeted -warnings-as-errors)
