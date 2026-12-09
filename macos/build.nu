#!/usr/bin/env nu

# Build the macOS Ghostty app using xcodebuild with a clean environment
# to avoid Nix shell interference (NIX_LDFLAGS, NIX_CFLAGS_COMPILE, etc.).

def main [
    --scheme: string = "Ghostty"       # Xcode scheme (Ghostty, DockTilePlugin)
    --configuration: string = "Debug"  # Build configuration (Debug, Release, ReleaseLocal)
    --action: string = "build"         # xcodebuild action (build, test, clean, etc.)
    --build-dir: string                # Optional separate build products directory
    --derived-data-dir: string         # Optional separate Xcode build cache
    --arch: string                     # Build for a single macOS architecture
    --legacy-install                   # Keep the identity of an existing local install
    --version: string                  # Version shown to users
    --build-number: int                # Increasing bundle version used by Sparkle
    --update-public-key: string        # Enable GitHub Releases updates in a Release build
] {
    let project = ($env.FILE_PWD | path join "Ghostty.xcodeproj")
    let products = ($build_dir | default ($env.FILE_PWD | path join "build"))
    let derived_data = if $derived_data_dir == null { [] } else { [-derivedDataPath $derived_data_dir] }
    let architecture = if $arch == null { [] } else { [-arch $arch] }
    let bundle_id = if $legacy_install { ["EMBODIED_RELEASE_LOCAL_BUNDLE_ID=dev.embodied.ghostty"] } else { [] }
    let version_settings = if $version == null { [] } else { [$"MARKETING_VERSION=($version)"] }
    let build_settings = if $build_number == null { [] } else { [$"CURRENT_PROJECT_VERSION=($build_number)"] }
    let update_settings = if $update_public_key == null {
        []
    } else {
        if $configuration != "Release" or $scheme != "Ghostty" {
            error make {msg: "GitHub Releases updates are available for the Ghostty Release build."}
        }
        if $version == null or $build_number == null or $build_number < 1 {
            error make {msg: "An update-enabled release requires --version and a positive --build-number."}
        }
        if not ($update_public_key =~ '^[A-Za-z0-9+/]{43}=$') {
            error make {msg: "Use the Sparkle Ed25519 public key from generate_keys -p."}
        }
        [
            "CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO"
            "INFOPLIST_PREPROCESSOR_DEFINITIONS=EMBODIED_ENABLE_UPDATES=1"
            "EMBODIED_UPDATE_FEED_URL=https://github.com/ctbfl/embodied-terminal/releases/latest/download/appcast.xml"
            $"EMBODIED_UPDATE_PUBLIC_KEY=($update_public_key)"
        ]
    }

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
        ...$architecture
        ...$bundle_id
        ...$version_settings
        ...$build_settings
        ...$update_settings
        ...$skip_testing
        $action)
}
