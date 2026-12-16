# Agent Guidelines for ScreenStay-mac

## Mandatory Build Number Rule (`CFBundleVersion`)

- **Every build MUST increment `CFBundleVersion` by `+1`**, including local test builds and non-release builds, so test artifacts are always distinguishable.
- Always build `ScreenStay.app` via `./build.sh`. `build.sh` automatically increments `CFBundleVersion` in `Resources/Info.plist` (`+1`) after compilation succeeds and preserves the inline XML marker comment.
- **Never reset, roll back, or reuse a previous `CFBundleVersion`.** If you ever assemble or update a bundle without running `./build.sh`, increment `CFBundleVersion` in `Resources/Info.plist` by `+1` manually.
- Do not change `CFBundleShortVersionString` unless the user explicitly asks for a version bump.
- Only set `SCREENSTAY_SKIP_BUILD_BUMP=1` when the user explicitly requests skipping the build number increment.

## Standard Build & Verification Commands

```bash
./build.sh
./ScreenStay.app/Contents/MacOS/ScreenStay --version
./ScreenStay.app/Contents/MacOS/ScreenStay --selftest-agents
```
