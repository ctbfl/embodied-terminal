# macOS Ghostty Application

- Use `swiftlint` for formatting and linting Swift code.
- If code outside of `macos/` directory is modified, use
  `zig build -Demit-macos-app=false` before building the macOS app to update
  the underlying Ghostty library.
- Use `macos/build.nu` to build the macOS app, do not use `zig build`
  (except to build the underlying library as mentioned above).
  - Build: `macos/build.nu [--scheme Ghostty] [--configuration Debug] [--action build]`
  - Output: `macos/build/<configuration>/Embodied Terminal.app` (e.g. `macos/build/Debug/Embodied Terminal.app`)
- Run unit tests directly with `macos/build.nu --action test`
- Install the current build locally with `python3 macos/install.py`. Quit the
  installed instance first. The installer keeps the application path stable
  for Dock shortcuts and signs with the local Apple Development identity.

## Upstream Ghostty updates

- Keep pane upload code in `Sources/Features/SSH` and media preview code in
  `Sources/Features/MediaPreview`. AppDelegate and SurfaceView provide the
  AppKit and SwiftUI entry points.
- Use fictional SSH aliases and reserved example domains in documentation
  and test fixtures. Keep personal hostnames, usernames, and paths out of
  published examples.
- When merging a Ghostty release, review the SSH wrapper in `src/cli/ssh.zig`
  and the `ssh_pwd` action in Zig, `include/ghostty.h`, and Swift together.
- Run the Zig SSH tests with `zig build test -Dtest-filter=SSH -Demit-macos-app=false`
  and run the macOS unit tests. Smoke-test a direct SSH alias and a relay route.
  Check that the upload sheet follows a remote directory change, Tab completion
  queries the expected host, and uploaded files land there. Also check that
  clipboard preview still follows the selected SSH pane and can save a copy.

## AppleScript

- The AppleScript scripting definition is in `macos/Ghostty.sdef`.
- Guard AppleScript entry points and object accessors with the
  `macos-applescript` configuration (use `NSApp.isAppleScriptEnabled`
  and `NSApp.validateScript(command:)` where applicable).
- In `macos/Ghostty.sdef`, keep top-level definitions in this order:
  1. Classes
  2. Records
  3. Enums
  4. Commands
- Test AppleScript support:
  (1) Build with `macos/build.nu`
  (2) Launch and activate the app via osascript using the absolute path
      to the built app bundle:
      `osascript -e 'tell application "<absolute path to build/Debug/Embodied Terminal.app>" to activate'`
  (3) Wait a few seconds for the app to fully launch and open a terminal.
  (4) Run test scripts with `osascript`, always targeting the app by
      its absolute path (not by name) to avoid calling the wrong
      application.
  (5) When done, quit via:
      `osascript -e 'tell application "<absolute path to build/Debug/Embodied Terminal.app>" to quit'`
