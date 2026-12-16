@AGENTS.md

## Reminder for Claude

- Every build (including non-release/test builds) must increment `CFBundleVersion` in `Resources/Info.plist` by `+1`.
- Always use `./build.sh` (which auto-increments `CFBundleVersion` and preserves the inline XML comment), and never reset or reuse build numbers.
