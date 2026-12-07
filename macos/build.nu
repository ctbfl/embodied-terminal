#!/usr/bin/env nu

# Build the macOS Ghostty app using xcodebuild with a clean environment
# to avoid Nix shell interference (NIX_LDFLAGS, NIX_CFLAGS_COMPILE, etc.).

def main [
    --scheme: string = "Ghostty"       # Xcode scheme (Ghostty, DockTilePlugin)
    --configuration: string = "Debug"  # Build configuration (Debug, Release, ReleaseLocal)
    --action: string = "build"         # xcodebuild action (build, test, clean, etc.)
    --build-dir: string                # Optional separate build products directory
    --derived-data-dir: string         # Optional separate Xcode build cache
    --legacy-install                   # Keep the identity of an existing local install
] {
    let project = ($env.FILE_PWD | path join "Ghostty.xcodeproj")
    let products = ($build_dir | default ($env.FILE_PWD | path join "build"))
    let derived_data = if $derived_data_dir == null { [] } else { [-derivedDataPath $derived_data_dir] }
    let bundle_id = if $legacy_install { ["EMBODIED_RELEASE_LOCAL_BUNDLE_ID=dev.embodied.ghostty"] } else { [] }

    # Skip UI tests for CLI-based invocations because it requires
    # special permissions.
    let skip_testing = if $action == "test" {
        [-skip-testing GhosttyUITests]
    } else {
        []
    }

    (^env -i
        $"HOME=($env.HOME)"
        "PATH=/usr/bin:/bin:/usr/sbin:/sbin"
        xcodebuild
        -project $project
        -scheme $scheme
        -configuration $configuration
        $"SYMROOT=($products)"
        ...$derived_data
        ...$bundle_id
        ...$skip_testing
        $action)
}
