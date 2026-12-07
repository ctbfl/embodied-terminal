<div align="center">

<img src="docs/media/icon.png" width="128" alt="Embodied Terminal icon">

# Embodied Terminal

**See what your robot did without leaving the terminal.**

A native macOS terminal for robotics and embodied AI research, built on [Ghostty](https://github.com/ghostty-org/ghostty).

[Features](#features) &nbsp;&nbsp; [Get started](#get-started) &nbsp;&nbsp; [SSH setup](#ssh-setup) &nbsp;&nbsp; [Full demo video](docs/media/demo.mp4)

<a href="docs/media/demo.mp4"><img src="docs/media/demo.gif" width="100%" alt="Copying a remote path opens the rollout video beside the cursor, and an expanded image is zoomed in on the failed insertion"></a>

<sub>Interface animation with sample data. The robot footage was simulated in MuJoCo.</sub>

</div>

Your robot runs on one machine, your policy trains on another, and your coding agent writes its results to a third. Each time you want to look at a rollout, you end up typing an `scp` command and hunting for the file on your Mac.

With Embodied Terminal, you copy the path and the file opens next to your cursor. When you want to send something back, you drag it into the pane.

## Features

### Copy a path to open the file

Select a path in a local or SSH pane and press <kbd>⌘</kbd><kbd>C</kbd>. The file opens in a small preview card, and keyboard focus stays in the terminal.

| Type | Formats |
| --- | --- |
| Video | MP4, MOV, M4V |
| Images | PNG, JPEG, GIF, WebP, HEIC, TIFF, BMP |
| Documents | PDF, and Markdown with LaTeX display formulas |
| Audio | MP3, WAV, M4A, AIFF |

Expand an image to zoom and pan over the original pixels. You can save a copy of any previewed file to your Mac. Remote previews support files up to 100 MB, and Markdown files can be up to 4 MB.

### Read your agent's notes with the formulas rendered

Markdown previews render LaTeX display blocks written between `\[` and `\]`. You can also copy a single block, with its delimiters, to preview that formula on its own.

<img src="docs/media/notes.png" width="100%" alt="A Markdown note from a remote machine with a rendered formula">

### Drop a file to send it to that machine

Drag files from Finder onto an SSH pane. On supported Linux servers, the upload sheet starts in the directory your remote shell is in. Press <kbd>Tab</kbd> to complete remote folder names.

When the upload finishes, click **Copy Remote Paths** and paste them to your agent. An upload never replaces a file that is already there.

<img src="docs/media/upload.png" width="100%" alt="The upload sheet with a remote directory filled in">

### Know which machine you are typing into

Each pane shows its SSH host above the prompt, and you can add a title of your own. The robot controller, the simulator and the training server stay easy to tell apart.

<img src="docs/media/panes.png" width="100%" alt="Three panes labelled with their SSH hosts and custom titles">

## Get started

This first public version is a source preview, so you build the app yourself. The build has been tested with Zig 0.17.1, Xcode 27.0 and Nushell 0.117.0.

1. Build and open the app from the repository root:

   ```sh
   zig build -Demit-macos-app=false -Doptimize=ReleaseFast
   macos/build.nu --configuration ReleaseLocal
   open "macos/build/ReleaseLocal/Embodied Terminal.app"
   ```

2. Open **Settings → Media Preview** and turn on **Automatically preview copied media paths**.

3. Connect with `ssh your-host` as usual, then copy the absolute path of a video or image.

A fresh Xcode installation also needs the Metal Toolchain. If `xcrun --sdk macosx metal --version` reports that it is missing, run `xcodebuild -downloadComponent MetalToolchain`.

Themes, fonts and key bindings use Ghostty's configuration options, which are covered in the [Ghostty documentation](https://ghostty.org/docs).

## SSH setup

Embodied Terminal uses the aliases in your `~/.ssh/config`. Previews and uploads follow the active pane’s SSH destination, so files come from the machine you are looking at. If the app cannot confirm the final host, it stops and tells you.

| How you connect | What you need to do |
| --- | --- |
| Directly, or through `ProxyJump` | Nothing. File transfers work with your existing alias. |
| Through a gateway that holds the credentials | Add one `RemoteCommand` to the alias, as shown below. |
| By typing `ssh` inside a remote shell | Open a new pane to the final host before you transfer files. |

For a gateway, describe the second login with standard OpenSSH syntax:

```sshconfig
Host lab-via-gateway
    HostName gateway.example.org
    RequestTTY force
    RemoteCommand exec ssh -t -o BatchMode=yes compute-node
```

Here `compute-node` is the SSH alias on the gateway. Connect with `ssh lab-via-gateway`, and file transfers go to the same final host as the pane.

The final host must offer SFTP. Scripted destinations are not supported for automatic transfers. The upload sheet can fill in the current directory on Linux servers that expose it.

## Development

Run the macOS unit tests with `macos/build.nu --action test`.

To install a local build, run `python3 macos/install.py`. The installer needs an Apple Development signing identity and places the app at `/Applications/Embodied Terminal.app`, so Dock shortcuts keep working. If you have an installation from before the rename, it updates that copy in place. Automatic updates are disabled in this source preview.

The [contributing guide](CONTRIBUTING.md) explains how the project stays close to upstream Ghostty.

## Credits and license

Embodied Terminal is an independent fork of [Ghostty](https://github.com/ghostty-org/ghostty) and is not affiliated with the Ghostty project. The combined application is distributed under [GPL-3.0-or-later](LICENSE). The original Ghostty code retains its [MIT license](LICENSES/Ghostty-MIT.txt) and copyright notice. See the [copyright and license notices](LICENSES/NOTICE.txt) for details. The robot model in the demo comes from [MuJoCo Menagerie](https://github.com/google-deepmind/mujoco_menagerie).
