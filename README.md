<div align="center">

<img src="docs/media/icon.png" width="128" alt="Embodied Terminal icon">

# Embodied Terminal

**English** · [简体中文](README.zh-CN.md)

**See what your robot did without leaving the terminal.**

A native macOS and Linux terminal for robotics and embodied AI research, built on [Ghostty](https://github.com/ghostty-org/ghostty).

**[Download for Apple Silicon](https://github.com/ctbfl/embodied-terminal/releases/latest)** &nbsp;&nbsp; [Ubuntu build](docs/ubuntu-parity.md) &nbsp;&nbsp; [Features](#features) &nbsp;&nbsp; [Get started](#get-started) &nbsp;&nbsp; [SSH setup](#ssh-setup) &nbsp;&nbsp; [Full demo video](docs/media/demo.mp4)

<a href="docs/media/demo.mp4"><img src="docs/media/demo.gif" width="100%" alt="Copying a remote path opens the rollout video beside the cursor, and an expanded image is zoomed in on the failed insertion"></a>

<sub>Interface animation with sample data. The robot footage was simulated in MuJoCo.</sub>

</div>

Your robot runs on one machine, your policy trains on another, and your coding agent writes its results to a third. Each time you want to look at a rollout, you end up typing an `scp` command and hunting for the downloaded file.

With Embodied Terminal, you copy the path and the file opens next to your cursor. When you want to send something back, you drag it into the pane.

## Features

### Copy a path to open the file

Select a path in a local or SSH pane and press <kbd>⌘</kbd><kbd>C</kbd> on macOS or <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>C</kbd> on Linux. The file opens in a small preview card, and keyboard focus stays in the terminal.

Click an OSC 8 `file://` link to preview a supported file.

| Type | Formats |
| --- | --- |
| Video | MP4, MOV, M4V |
| Images | PNG, JPEG, GIF, WebP, HEIC, TIFF, BMP |
| Documents | PDF, and Markdown with LaTeX display formulas |
| Audio | MP3, WAV, M4A, AIFF |

Expand an image to zoom and pan over the original pixels. You can save a copy of any previewed file locally. Remote audio and video stream on demand. On macOS, large PDFs can show the first page while the full document downloads. Remote images, audio and PDFs have a 100 MiB limit, Markdown has a 4 MiB limit and text or code has a 1 MiB limit.

### Read your agent's notes with the formulas rendered

Markdown previews show images from the same machine as the document. A relative path like `![Plot](figures/plot.png)` starts in the Markdown file’s directory, including when you open it over SSH. Reference links, embedded base64 images and standalone `<img src="…">` tags also work.

Web images stay unloaded until you click **Load image**. To load them automatically, enable **Automatically load web images in Markdown** in **Settings → Media Preview** on macOS or right-click a Linux terminal pane and choose **Preview Settings…**. This allows image hosts to receive requests from your computer.

Use `![Rollout](./videos/run.mp4)` to embed an MP4 or `[![Rollout](cover.png)](./videos/run.mp4)` to supply a poster. HTML `<video src="…">` and `<video><source src="…"></video>` work too. A regular `[link](./videos/run.mp4)` stays a link until you click it.

Click to play a local, SSH, or web video. Only explicit `.mp4` paths start the player. Video data loads on demand, playback pauses when the video scrolls out of view, and starting another video stops the previous one.

Markdown previews render LaTeX display blocks written between `\[` and `\]`. You can also copy a single block, with its delimiters, to preview that formula on its own.

<img src="docs/media/notes.png" width="100%" alt="A Markdown note from a remote machine with a rendered formula">

### Drop a file to send it to that machine

Drag files from your file manager onto an SSH pane. On supported Linux servers, the upload sheet starts in the directory your remote shell is in. Press <kbd>Tab</kbd> to complete remote folder names.

When the upload finishes, click **Copy Remote Paths** on macOS or **Copy Paths** on Linux and paste them to your agent. An upload never replaces a file that is already there.

<img src="docs/media/upload.png" width="100%" alt="The upload sheet with a remote directory filled in">

### Know which machine you are typing into

Each pane shows its SSH host above the prompt, and you can add a title of your own. The robot controller, the simulator and the training server stay easy to tell apart.

<img src="docs/media/panes.png" width="100%" alt="Three panes labelled with their SSH hosts and custom titles">

## Get started

### Ubuntu

[Build or install Embodied Terminal](docs/ubuntu-parity.md) as a native `.deb` on Ubuntu 26.04 or as a Flatpak on Ubuntu 24.04. Start it with `embodied-terminal` or `flatpak run dev.embodied.terminal`, respectively. The GTK app uses your host shell, OpenSSH configuration and agent. Right-click a pane for **Preview Settings…** or **Upload Files…**. Hold Alt while dropping files to paste their local paths.

### macOS

1. Download the Apple Silicon `.dmg` from the [latest release](https://github.com/ctbfl/embodied-terminal/releases/latest). Open it and drag **Embodied Terminal** into **Applications**.
2. Connect with `ssh your-host` as usual, then copy the absolute path of a video or image.

Copied paths are previewed automatically. You can change this under **Settings → Media Preview**.

When your build has **Check for Updates…** in the **Embodied Terminal** menu, you can install new versions from the app. To move from an older build without that menu item, install the latest DMG once.

Themes, fonts and key bindings use Ghostty's configuration options, which are covered in the [Ghostty documentation](https://ghostty.org/docs).

## SSH setup

Embodied Terminal uses the aliases in your `~/.ssh/config`. Copied paths are read from the SSH connection registered to the focused pane, even while Codex or Vim is running. Relative paths start in the remote shell’s working directory. If the program uses a different directory, copy an absolute path.

| Connection | Server key on your computer | Jump host | What to do |
| --- | --- | --- | --- |
| Direct | Yes | No | Nothing |
| `ProxyJump` | Yes | Yes | Nothing |
| Gateway login | No | Yes | Add the config below |

Only a gateway login needs this entry in `~/.ssh/config`:

```sshconfig
Host <shortcut-name>
  HostName <gateway-address>
  RequestTTY force
  RemoteCommand exec ssh -t -o BatchMode=yes <target-server>
```

Your computer must reach the gateway over SSH without a password, and the gateway must reach the target server the same way. Use the name that the gateway uses for the target server. Then connect with `ssh <shortcut-name>`, and file transfers go to the target server.

The final host must offer SFTP. If you manually run `ssh` from host A to host B, copied paths still open on A. Open a pane connected to B to preview or upload files there. Scripted destinations are not supported for automatic transfers. The upload sheet can fill in the current directory on Linux servers that expose it.

## Development

For Linux, see the [Ubuntu build and test guide](docs/ubuntu-parity.md).

### macOS

Source builds have been tested with Zig 0.17.1, Xcode 27.0 and Nushell 0.117.0. Run these commands from the repository root to build and open the app.

```sh
zig build -Demit-macos-app=false -Doptimize=ReleaseFast
macos/build.nu --configuration ReleaseLocal
open "macos/build/ReleaseLocal/Embodied Terminal.app"
```

A fresh Xcode installation also needs the Metal Toolchain. If `xcrun --sdk macosx metal --version` reports that it is missing, run `xcodebuild -downloadComponent MetalToolchain`.

Run the macOS unit tests with `macos/build.nu --action test`.

To install a local build, run `python3 macos/install.py`. The installer needs an Apple Development signing identity and places the app at `/Applications/Embodied Terminal.app`, so Dock shortcuts keep working. If you have an installation from before the rename, it updates that copy in place. Updates are available from [GitHub Releases](https://github.com/ctbfl/embodied-terminal/releases).

### Prepare an in-app update

Use the `bin` directory from the [Sparkle tools](https://sparkle-project.org/documentation/publishing/). Generate the project's key once with `generate_keys --account dev.embodied.terminal`. The private key stays in Keychain. Build with the public key and use a build number greater than the previous release's `CFBundleVersion`.

```sh
macos/build.nu --configuration Release --arch arm64 --version "$version" --build-number "$build_number" \
  --update-public-key "$("$sparkle_bin/generate_keys" --account dev.embodied.terminal -p)"
```

Sign with Developer ID, notarize, and staple the final DMG before generating the appcast. Put the completed DMG in a fresh release directory and generate its signed update feed with Sparkle.

```sh
repo_url=https://github.com/ctbfl/embodied-terminal
tag="v$version"
"$sparkle_bin/generate_appcast" --account dev.embodied.terminal --maximum-deltas 0 \
  --download-url-prefix "$repo_url/releases/download/$tag/" \
  --link "$repo_url/releases/tag/$tag" "$release_directory"
```

Attach the DMG and `appcast.xml` to the same draft GitHub Release, then publish it as the latest stable release. Sparkle fetches the feed at `releases/latest/download/appcast.xml` and uses the versioned DMG URL from that feed.

The [contributing guide](CONTRIBUTING.md) explains how the project stays close to upstream Ghostty.

## Credits and license

Embodied Terminal is an independent fork of [Ghostty](https://github.com/ghostty-org/ghostty) and is not affiliated with the Ghostty project. The combined application is distributed under [GPL-3.0-or-later](LICENSE). The original Ghostty code retains its [MIT license](LICENSES/Ghostty-MIT.txt) and copyright notice. See the [copyright and license notices](LICENSES/NOTICE.txt) for details. The robot model in the demo comes from [MuJoCo Menagerie](https://github.com/google-deepmind/mujoco_menagerie).
