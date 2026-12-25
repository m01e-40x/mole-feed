# 构建和测试共用的设置。
sdk="$(xcrun --sdk macosx --show-sdk-path)"
flags=(-sdk "$sdk" -target arm64-apple-macos14.4 -swift-version 5 -strict-concurrency=targeted -warnings-as-errors)
