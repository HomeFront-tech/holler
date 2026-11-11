# Holler map
reviewed: 2026-11-10

- `Sources/`: the app (Swift, AppKit). Pure decision logic (`HotkeyMachine`, `Transcript`, `Spacing`, `MediaPlan`,
  `UpdatePlan`, `LivePlan`) has no AppKit dependency and is covered by `Tests/SelfTest.swift` (`Holler --selftest`), which also
  covers the overlay layout (`GhostLayout` in `Ghost.swift`) and the helper-tool runner (`runTool` in `Media.swift`).
- Tests: `tools/test.sh` is the safe suite (self-tests, speech through `--transcribe`, off-screen overlay pictures
  from `Tests/GhostPictures.swift`, browser harness self-check); run it before every commit. Live suites that take
  over the Mac and need the owner's OK: `tools/e2e.sh` and `Tests/web` (Playwright, `npm run live`).
- `build.sh`: build, sign with the stable identity in `.signing/`, `--test`, `--install`, `--open`.
- `tools/release`: publish a release (installed copies self-update). `tools/fn-press.swift`: presses Fn by software.
- `VERSION`: current version; only `tools/release` changes it.
- Rules: never log or store dictated text or text-field contents; never swallow modifier (flagsChanged) events;
  every release is signed by the same identity; keep the self-tests passing.
- `build/`, `.signing/`, `local/` are gitignored and never published.
