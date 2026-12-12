# Embodied Terminal on Linux

[Install](#choose-an-installation) · [Use the app](#use-the-desktop-app) · [SSH](#shell-integration-for-ssh) · [Settings](#optional-settings) · [Tests](#run-the-linux-checks) · [Performance](#performance-review)

For the Apple Silicon app, see [macOS installation](../README.md#macos).

## Choose an installation

The native DEB and Flatpak both run the GTK app and use your host shell and OpenSSH. Choose one per desktop account. They share a desktop file ID and D-Bus name, so parallel installs can make launchers and desktop activation ambiguous.

The instructions below cover both local packages and source builds. To build from source, start from the repository root on your chosen branch. For a fresh checkout, run

```sh
git clone https://github.com/ctbfl/embodied-terminal.git
cd embodied-terminal
```

| Target | Install | Start | Updates |
| --- | --- | --- | --- |
| Ubuntu 26.04 amd64 | [Native DEB](#native-ubuntu-2604-package) | `embodied-terminal` | Install a newer DEB with APT |
| Ubuntu 24.04 amd64 and other compatible Flatpak hosts | [Flatpak](#flatpak) with the GNOME 50 runtime | `flatpak run dev.embodied.terminal` | Configured Flatpak origin or a newer local bundle |

The tracked Ghostty revision requires GTK 4.18 and libadwaita 1.7. The Papers 50 reader uses libadwaita 1.8 or later and Poppler 25.07 or later for the native GTK 4 PDF view. Ubuntu 24.04 ships GTK 4.14 and libadwaita 1.5. Keep those system libraries intact. The native package targets Ubuntu 26.04 and its library ABIs. A different Debian or Ubuntu release needs its own dependency check and build. Local builds do not configure a public update repository.

### Native Ubuntu 26.04 package

If you already have a DEB, run the following commands from the directory containing it. Substitute the filename of your package. APT resolves runtime dependencies.

```sh
sudo apt install ./embodied-terminal_0.1.1~dev.linux12_amd64.deb
embodied-terminal
```

The executable and shell resources live under `/usr/lib/embodied-terminal`. An existing Ghostty installation can keep its own files.

For a build from source, put Zig 0.17.1 on PATH and run from the repository root.

```sh
sudo apt install build-essential curl pkg-config cmake meson ninja-build gettext patchelf flex bison \
  libgtk-4-dev libadwaita-1-dev libgtk4-layer-shell-dev libgtksourceview-5-dev \
  libxml2-dev libxml2-utils libbz2-dev python3-gi gir1.2-adw-1 \
  libjson-glib-dev libsoup-3.0-dev libglycin-gtk4-2-dev libgstreamer-plugins-base1.0-dev \
  libpoppler-glib-dev libturbojpeg0-dev libexempi-dev appstream desktop-file-utils patch
dist/linux/build-deb.sh
```

The script verifies and builds Blueprint 0.20.4, MD4C 0.6, Lasem and Papers 50.3 in its output directory. MD4C, Lasem and the PDF reader ship as private libraries. Ubuntu’s MD4C 0.5.2 shifts Markdown table cells when the first column is empty. Install the resulting DEB with `sudo apt install` using the path printed by the build script.

### Flatpak

On Ubuntu 24.04, use the GNOME 50 runtime to keep the desktop libraries unchanged. Configure Flathub for the runtime and SDK dependencies.

```sh
sudo apt install flatpak openssh-client
flatpak remote-add --user --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo
```

If you already have a local bundle, run these commands from its directory.

```sh
flatpak install --user flathub org.gnome.Platform//50
flatpak install --user --bundle --or-update ./Embodied-Terminal-x86_64.flatpak
flatpak run dev.embodied.terminal
```

To build the bundle yourself, run the following commands from the repository root. The [manifest](../flatpak/com.mitchellh.ghostty.yml) fetches Zig 0.17.1, MD4C, Lasem and the other pinned dependencies. It retains the upstream filename and installs the app as `dev.embodied.terminal`.

```sh
sudo apt install flatpak-builder appstream-compose
out="$PWD/output/$(date +%y%m%d-%H%M%S)-ubuntu"
mkdir -p "$out"
export TMPDIR="$out"
flatpak-builder --user --install-deps-from=flathub --state-dir="$out/state" \
  --repo="$out/repo" "$out/app" flatpak/com.mitchellh.ghostty.yml
flatpak build-bundle --runtime-repo=https://flathub.org/repo/flathub.flatpakrepo \
  "$out/repo" "$out/Embodied-Terminal-x86_64.flatpak" \
  dev.embodied.terminal stable
flatpak install --user --bundle --or-update "$out/Embodied-Terminal-x86_64.flatpak"
```

Start it from the application launcher or run `flatpak run dev.embodied.terminal`. For a separate debug installation use `flatpak/com.mitchellh.ghostty-debug.yml`, app ID `dev.embodied.terminal-debug` and branch `tip`. The executable inside the package remains `ghostty`.

The Flatpak can read your home directory, access the network and devices for terminals and graphics, and launch host commands. Shells and SSH run with your user permissions. Install only builds you trust. The runtime's installed codecs determine media support.

## Use the desktop app

Select a path or formula in a terminal pane and press **Ctrl+Shift+C** to copy and preview it. This is the recommended Linux shortcut. **Ctrl+C** also copies a selection, but without one it sends an interrupt to the running command.

- The preview floats beside the pointer, keeping keyboard focus in the terminal. Clicking a plain path does not open a preview. Drag the filename to move the preview beyond the terminal. Click the content or the expand button to enlarge the preview at the original pointer location. On X11 it flips to the other side when space runs out. On Wayland the compositor positions the popup. Shrinking restores the compact card’s last position. Supported OSC 8 file links open a preview directly. Right-click a pane and choose **Preview Settings…** to disable automatic previews or change renderers.
- Click **Add title** next to the machine name. Press Return to save or Escape to discard the edit. Pane labels last until the pane closes.
- Use `ssh your-alias` from the integrated host shell. Drop files on that pane or choose **Upload Files…**. Check the host and destination, use Tab to complete directory names and confirm the upload. Alt-drop pastes paths. To supply the shell directory when procfs is unavailable, choose **Copy SSH Directory Tracking Command** for the remote shell and run it in that session.
- Direct SSH, ProxyJump and a literal SSH RemoteCommand on a gateway require SFTP on the destination. For manually nested or scripted SSH, connect directly in a new pane. A missing or stale control socket prevents transfer.
- In the application menu, **Check for Updates…** uses the installed Flatpak's enabled, signed origin. Native installs show package manager instructions. You can download before installing. Open the updated app separately and close the old one after saving your work. A standalone development bundle has no official update feed. Rebuild or install a newer bundle to upgrade. Keep the previous bundle for rollback. With a signed remote, use `flatpak remote-info --log REMOTE dev.embodied.terminal` and `flatpak update --user --commit=REVISION dev.embodied.terminal` to choose a retained revision.

### Shell integration for SSH

With the default settings, Bash, Zsh, Fish and Nushell load the integration automatically. In Elvish, run `use ghostty-integration` before connecting. The SSH wrapper registers the connection so previews and uploads can reuse it. Running `/usr/bin/ssh` directly bypasses that step. The pane can still show the host name even when transfers are unavailable.

GTK watches each pane's private registration directory. The wrapper checks its foreground process group before publishing the badge. Removing the registration clears it. For clients that bypass the wrapper, entering raw mode can trigger one local process lookup. Other raw-mode applications can trigger that lookup too. No periodic host command runs to maintain the badge. Transfers independently verify the foreground job and session ID.

### Optional settings

Right-click a terminal pane and choose **Preview Settings…**. **Preview copied paths and formulas** is on by default. **Automatically load web images in Markdown** is off by default. Leave it off to fetch each web image or poster only when you click **Load image**. Turning it on lets image hosts receive requests as you read.

The default configuration locations depend on the installation.

| Package | Terminal settings | Preview preferences |
| --- | --- | --- |
| DEB | `~/.config/ghostty/config.ghostty` | `~/.config/embodied-terminal/preview.json` |
| Flatpak | `~/.var/app/dev.embodied.terminal/config/ghostty/config.ghostty` | `~/.var/app/dev.embodied.terminal/config/embodied-terminal/preview.json` |

Use the terminal settings file for optional bindings such as these.

```ini
window-save-state = always
undo-timeout = 30s
keybind = ctrl+f2=toggle_quick_terminal
keybind = ctrl+f3=toggle_secure_input
keybind = ctrl+f6=undo
keybind = ctrl+f7=redo
```

Timed undo keeps a closed terminal alive until the timeout. Restoring a saved layout starts new shells in the saved directories. Temporary titles, old processes and SSH connections do not survive an application restart.

GTK private input pauses clipboard previews, restricts automation and requests private input from the input method. Linux cannot guarantee macOS Secure Keyboard Entry. X11 placement, floating and resize increments depend on window manager support. On Wayland, layer shell enables edge placement. For immediate keyboard capture there, set `quick-terminal-keyboard-interactivity = exclusive`. GNOME controls the position and stacking of its regular auto-hiding window. Global hotkeys require desktop support.

### Desktop automation

Enable `gtk-automation = true` and `gtk-single-instance = true`, restart the app and focus a pane. A caller on the session bus must receive approval. A grant lasts for the life of that connection and can expose terminal output and permit command execution. The following command requests a list of windows, tabs and panes.

```sh
gdbus call --session --dest dev.embodied.terminal \
  --object-path /dev/embodied/terminal/Control --method dev.embodied.terminal.Control.List
```

The same interface provides `Perform(pane, operation, value)` with three strings. Use a pane ID from `List`. Available operations are `focus`, `title`, `selection`, `visible`, `contents`, `text`, `key`, `mouse` and `action`. For example, `action` with `new_split:right` creates a split. Approved clients can subscribe to `SelectionChanged`. AppleScript, Shortcuts, Dock and Sparkle are macOS services. Linux uses D-Bus, desktop launchers and Flatpak.

## Preview implementation

Both packages run the Zig terminal and native GTK features without an embedded interpreter or web view. Python is used by development tools, including the Blueprint compiler and desktop test driver.

- Plain text uses GtkTextView with undo disabled. Code uses GtkSourceView with line numbers in the expanded view. Complete source files up to 256 KiB get syntax highlighting. The preview reads up to 1 MiB of text or code and 4 MiB of Markdown. Saving a copy uses the original file.
- Markdown uses the bundled Noto Sans SC variable font for Chinese and Latin text. Code keeps the system monospace font with Noto Sans SC as a fallback. The reader loads its own Pango font map on the parsing worker. The terminal and plain text view keep their existing fonts. The font and its SIL Open Font License ship together in `share/ghostty/fonts`.
- The native reader follows the heading scale and spacing of [GitHub Markdown](https://github.com/sindresorhus/github-markdown-css) and the [VS Code Markdown preview](https://github.com/microsoft/vscode/blob/main/extensions/markdown-language-features/media/markdown.css). AdwClampScrollable centers the reading column. GTK paints separators and code backgrounds behind the visible text, keeping them out of copied selections. A wide table rejoins the selection when the window has room.
- MD4C parses Markdown on a worker. Pango measures table cells. Long plain cells wrap, and wide text tables scroll horizontally. Tables with embedded pictures or math remain in the main text buffer. Fenced code is highlighted one visible block at a time, up to 32 KiB per block and 256 KiB per document. Lasem renders a subset of TeX. Unsupported expressions remain readable as source.
- Markdown images load near the viewport. Relative paths resolve beside the document, including over SFTP. Reference images, embedded base64 images and HTML `<img>` tags work too. Web images require a click on **Load image** unless **Automatically load web images in Markdown** is enabled in **Preview Settings…**. Repeated images share a texture, and offscreen textures can be evicted and loaded again. Unavailable images retain their alternative text.
- Markdown accepts MP4 links, embedded videos, linked posters and HTML `<video>` tags. Play opens a single inline GStreamer player for local, SSH or HTTP(S) video. Scrolling past it pauses playback. Opening another clip or closing the document releases the old player. Web posters follow the web image setting.
- A separate native decoder uses Cairo for ordinary 8-bit PNGs and libjpeg-turbo for scaled JPEGs. Compact image previews request up to 860 × 590 pixels. Zooming reuses the encoded image to request more detail. Glycin handles animations, images with embedded color profiles or orientation metadata and other formats. GStreamer handles audio and video, including seekable reads over the existing SSH session. Playback updates pause when the preview is hidden.
- PDFs scroll continuously in compact and expanded previews. The expanded reader offers previous and next page, zoom and fit width. Use the wheel, touchpad, arrow keys, Page Up, Page Down, Home or End. Ctrl with plus or minus changes zoom. Ctrl+0 fits the width. Inside the PDF reader, select text and press Ctrl+C to copy it. Only explicit HTTP and HTTPS links open externally.
- Both packages load the Papers GTK view and its Poppler backend in the terminal process on the first PDF request. No viewer process starts with the terminal. Local PDFs open through a read-only file descriptor. SSH documents transfer once up to the 100 MiB limit and use an anonymous memory file. Papers reads page sizes before display, renders the viewport and nearby pages on demand and manages a 48 MiB page cache target. This target does not cap total memory. The preview skips the separate document-wide annotation scan.
- Papers has an unstable API. Both packages pin the same version and backport [the upstream form factory fix](https://github.com/GNOME/papers/commit/8a292c78d3bcf36ed542151f298478595c77a8a1). Recheck the lifetime patch on upgrades. The native test requires the document to be released after closing a view with a render queued.

## Performance review

The first Linux port (26 commits from `b4a63ef44` through `0c2dbb438`) added avoidable idle and preview costs. The following checks used ReleaseFast builds on the same host, GNOME 50, Xvfb and Mesa software rendering. They measure the application and its preview processes. They do not estimate a physical display's latency, GPU memory or battery life.

| Check | First port | Revised implementation |
| --- | --- | --- |
| Flatpak host launches in 6 idle seconds, one pane | 6, 6, 6 | 0, 0, 0 |
| Same check with four panes | 23, 24, 24 | 0, 0, 0 |

The SSH wrapper publishes a session registration. GTK watches that directory. A direct SSH invocation can be identified on entry into raw mode using the existing terminal mode notification. Other raw-mode programs may also cause one local process lookup. Clipboard previews stay on the registered SSH route while a remote editor owns the PTY. Uploads still verify the foreground process before trusting a destination.

For a 26-byte file, the first WebKit and GtkSourceView implementations increased proportional set size (PSS) by 164.62 MiB and 22.03 MiB respectively in single trials. These figures include the clipboard operation, UI activity and shared memory accounting. They do not predict the cost of each additional preview.

With clipboard notifications disabled, the following runs used one fresh process per case. Each row shows the change from that process's own idle PSS. The first sample was taken after five seconds. Later opens used shorter intervals. The control copied an unrecognized string through the same OSC 52 path.

| Action | First open | Tenth open | Six seconds after closing |
| --- | --- | --- | --- |
| Copy only | +6.31 MiB | +1.60 MiB | +1.60 MiB |
| Earlier GtkSourceView text preview | +15.08 MiB | +12.68 MiB | +10.77 MiB |
| GtkTextView with the previous Python bridge | +7.18 MiB | +6.05 MiB | +8.09 MiB |

The variation warrants more samples before attributing an exact cost to a widget. Separately, an isolated GTK harness called the application's Python initializer after initializing libadwaita. Across three fresh processes, the median increase was 21.16 MiB PSS and 12.87 MiB private dirty memory. This includes CPython, the GTK bindings and pane imports. The previous build paid that cost once per application process before the first preview.

Startup and slow frames still need investigation. In five launches after warmup the baseline and native Markdown builds had median first frames of 2.73 s and 5.41 s. In 90 keystrokes per build, the 95th percentile time from key injection to a changed pixel was 22.71 ms and 25.89 ms. Both had outliers over 900 ms under software rendering.

### Native build measurements

The following run alternated three release builds under Xvfb with software rendering. The baseline precedes the feature port, the bridge build has native Markdown with embedded Python, and the native build includes the new C desktop features. There were five measured starts per build after warmup, plus 90 injected keys per build. Some runs overlapped compilation or other GUI tests. PSS depends on which other processes share the mapped libraries. Use private dirty memory to compare allocations less affected by this variation.

| Measurement | Baseline | Python bridge | Native |
| --- | ---: | ---: | ---: |
| Median first terminal frame | 4.24 s | 3.52 s | 3.27 s |
| Median process PSS | 208.89 MiB | 231.83 MiB | 194.26 MiB |
| Median private dirty memory | 134.30 MiB | 148.62 MiB | 135.54 MiB |
| Median key to PTY | 0.172 ms | 0.183 ms | 0.189 ms |
| 95th percentile key to PTY | 0.367 ms | 0.273 ms | 0.320 ms |
| Median key to pixel | 18.32 ms | 18.26 ms | 18.33 ms |
| 95th percentile key to pixel | 34.36 ms | 20.64 ms | 25.79 ms |

The native process saved 13.08 MiB of private dirty memory relative to the bridge. Median key-to-pixel time barely changed. The 95th percentile increased by 5.15 ms against the bridge on this run. Each of three six-second idle samples for the native build recorded zero host commands with both one and four panes. The application still used some CPU under software rendering. The median was 2.33% of one core with one pane and 1.50% with four. The samples are too short to rank pane counts.

### Input latency after packaging

After the builds and desktop tests finished, the same probe used a fresh Xvfb display and three runs of 100 keys per build. It injected a key, recorded when a process on the PTY received it and sampled a pixel until the terminal changed color. The final package includes the table height correction.

| Timing | Baseline | Python bridge | Native |
| --- | ---: | ---: | ---: |
| Median key to PTY | 0.166 ms | 0.161 ms | 0.181 ms |
| 95th percentile key to PTY | 0.261 ms | 0.260 ms | 0.267 ms |
| Median key to pixel | 18.35 ms | 18.33 ms | 18.34 ms |
| 95th percentile key to pixel | 19.62 ms | 21.49 ms | 67.78 ms |
| Slowest key to pixel | 1218.62 ms | 1035.47 ms | 1048.89 ms |

The native build had a worse 95th percentile on this run. All three builds had occasional delays above one second, even though every PTY receipt was under half a millisecond. Mesa reported software presentation on this display.

A second run rotated the launch order, restricted the harness to logical CPUs 0–5 and 16–21 and set `LP_NUM_THREADS=2` for the application. It again used 300 keys per build. These are benchmark settings only.

| Timing | Baseline | Python bridge | Native |
| --- | ---: | ---: | ---: |
| 95th percentile key to PTY | 0.214 ms | 0.201 ms | 0.212 ms |
| Median key to pixel | 18.31 ms | 18.17 ms | 18.17 ms |
| 95th percentile key to pixel | 19.74 ms | 19.26 ms | 21.34 ms |
| Slowest key to pixel | 366.71 ms | 751.80 ms | 582.55 ms |

The gap narrowed but the native build still had the highest 95th percentile. The runs changed multiple variables. They cannot identify a single cause or predict latency under hardware acceleration. Investigate the slow frames on a physical display before claiming a typing latency improvement.

### Native preview measurements

A GTK benchmark on Xvfb opened an 82,720-byte Markdown document with 32 Python code blocks. Each build ran one warmup and seven measured opens. The clock started when the widget received Markdown. The first frame is the GTK frame clock’s first `after-paint` with content. The highlighted frame is the first one with syntax tags on the initial code block. These times exclude the file read, clipboard and display hardware.

| Median | Previous build | Native build |
| --- | ---: | ---: |
| Text in the GTK buffer | 129.72 ms | 1.36 ms |
| First frame with text | 132.61 ms | 6.23 ms |
| First frame with highlighted code | 132.62 ms | 39.71 ms |

The native build also pipelines SFTP reads and writes, interrupts pending I/O on cancellation and releases a static file's channel after reading it. The application still needs physical Wayland and GPU measurements, including frame time and power use.

### PDF preview measurements

The release terminal on X11 with an RTX 5090 did not map Papers, Poppler, Exempi or the PDF module at startup. Opening a 12-page bilingual PDF in the expanded 2160 × 1520 preview raised process PSS from 166 to 264 MiB. A sample after closing showed 242 MiB with the file descriptor closed. This was one interactive run. The figures include GTK, the display driver and allocator retention. The application keeps the loaded GTK types resident. The 48 MiB page cache target is only one part of this cost.

In an isolated software-rendered GTK test on Wayland, a 135,445,972-byte PDF with 10,000 pages took 71 ms to load its metadata in a fresh process. This excludes first paint. The Papers job log showed four pages rendered on opening and four more after jumping to the last page. Zooming and 80 rapid scroll position changes brought the total to 20. A further idle second started no jobs. A separate allocator diagnostic after a long document closed reduced PSS from 100 to 34 MiB with a process-wide trim. The terminal does not force allocator trims. The release tests check the lifetime of the actual document and the colors rendered on the first, second and last pages.

### Markdown font measurements

An isolated Xwayland session used an AMD integrated GPU and the GNOME 50 Flatpak runtime. A 701-byte Chinese and English article had three headings, a table, inline code and a fenced Python block. Each trial opened a new 750 × 480 GTK window and waited for it to settle before passing the article to the reader. Timing ended at the first GTK `after-paint` with text. This excludes clipboard handling, file reads, window creation and display scanout.

| Reader | First open in two processes | Median of 22 repeat opens | 95th percentile of repeats |
| --- | ---: | ---: | ---: |
| System fallback | 60.98 / 41.00 ms | 10.51 ms | 22.09 ms |
| Bundled Noto Sans SC | 38.72 / 56.14 ms | 12.75 ms | 23.07 ms |

The four processes ran in the order old, new, new, old, with 12 trials each. Package builds ran concurrently. The first opens are individual observations. A separate software-rendered Xvfb run had outliers above 280 ms for both versions.

The subsequent layout revision used the same 701-byte article in a larger 1066 × 700 window. The new reader took 13.64 ms to paint the first text frame at the median of 22 repeat opens. The previous reader took 12.36 ms across 11 repeats. The AMD GPU driver timed out during the final previous-reader run. The comparison is incomplete. It does not establish a performance change. Software rendering also exercised 41 scroll positions in a 4,202-line document with headings, lists, links, quotes and code.

### Markdown media measurements

The GTK reader was compared with the Linux reader at `2590076bc` using the same 701-byte bilingual article, 1066 × 700 window, GNOME 50 SDK and Xvfb with software rendering. Both native harnesses used `-O2`. Four processes per revision each opened the article 12 times, in alternating order, with normal CPU affinity while packages built. Times start when setting the Markdown source on a mapped view. These measurements exclude clipboard delivery, file reads, window startup and physical display latency.

| Reader | Median text ready | Median first text paint | 95th percentile paint | Maximum paint |
| --- | ---: | ---: | ---: | ---: |
| Previous | 2.51 ms | 14.14 ms | 30.53 ms | 31.78 ms |
| With media | 2.57 ms | 15.56 ms | 29.71 ms | 627.53 ms |

A second run with thread scheduling counters measured median first paint of 13.98 and 13.68 ms respectively. The small median difference changed direction. The first run's 628 ms outlier occurred after text was ready at 2.89 ms. A separate 68-open trace reproduced a 713 ms frame with 705 ms of GTK thread run-queue wait recorded by Linux, 5.78 ms of GTK thread CPU time and 1.03 ms of parser thread CPU time. A 112 ms frame in that trace had no measured GTK run-queue wait. The cause of that delay remains unresolved. The test could not assign a cause to every slow frame.

A document with 100 MP4 references created four nearby placeholders in a 900 × 810 view. GStreamer remained uninitialized for the entire idle test. Two references to the same web image made zero requests before clicking and one after clicking. Enabling automatic loading made one request on reopening. The native tests cover playback, switching, failure, scrolling and release. The Ubuntu desktop test plays an inline video over SSH. A separate NVIDIA OpenGL check at 2× scale covered Chinese and English text, formulas, table cells, a local poster and a blocked web poster.

### Local PNG latency

A separate hardware-accelerated run used Xwayland on an AMD integrated GPU, GNOME 50 Flatpak and Linux 6.17. Each trial selected the same local path in Bash, pressed Ctrl+Shift+C and closed the card after it appeared. Timing starts immediately before sending the shortcut and ends at the first GTK after-paint signal following insertion of the image. It excludes physical display scanout. The file was a 1913 × 1913 RGB PNG of 1,544,569 bytes.

| Build | Trials | Median | Maximum |
| --- | ---: | ---: | ---: |
| Full frame via Glycin | 10 | 835.8 ms | 1141.0 ms |
| Scaled PNG development build | 24 | 101.4 ms | 530.7 ms |
| Installed bundle with scaled PNGs | 20 | 99.0 ms | 121.4 ms |

A standalone Glycin probe traced one 970 ms frame request to a 950 ms `F_ADD_SEALS` call on the 10,978,707-byte shared RGB buffer. A synthetic test with a separate writer process reproduced the delay on this host without GTK or a PNG. The native decoder decompresses the full PNG, scales it and sends a 590 × 590 premultiplied texture (1,392,400 bytes) through a pipe. The slower development run also recorded one 498 ms preview in which the decoder spent 400 ms waiting on the CPU run queue. These samples do not bound worst-case latency. Other image formats that still use Glycin may encounter the shared-memory delay.

### Expanded preview dragging

On a GNOME X11 desktop (3840 × 2160 at 60 Hz, 5120 × 2880 X11 coordinates), XTest sent two out-and-back drags along diagonals of 860 × ±215 desktop pixels. The driver requested one motion every 2 ms and recorded X11 window positions throughout the drag. The previous preview returned to its starting point but strayed up to 1165 pixels from the path. After delegating the move to the window manager, both the expanded preview and the terminal stayed within one pixel of the path in the same test.

This measures deviation from the path. A window can still lag behind the pointer along that path, particularly when input arrives faster than the display refreshes. The app begins one native move per expanded drag and does no extra work while idle.

## Run the Linux checks

The Ubuntu workflow builds both packages and tests the GTK desktop on each. Native tests cover the file rules, syntax highlighting, wide table layout, image eviction and reload, PNG transparency, PNG and JPEG scaling, continuous PDF scrolling across mixed page sizes, zoom, text copying, rendered page colors and document release. Desktop tests verify click-to-load HTTP images, deduplication and relative Markdown pictures over SFTP. The Flatpak job tests the native document widget in the build SDK. It runs the full Zig suite in a writable copy of the build tree, validates the desktop entry and AppStream metadata and installs the bundle. To exercise an installed release locally, use a graphical session with a session bus. From the repository root run these checks as an ordinary user.

```sh
sudo apt install openssh-server tmux dbus-bin at-spi2-core gir1.2-atspi-2.0 gir1.2-gtk-4.0 \
  python3-gi build-essential libglib2.0-dev pkg-config xvfb xauth xdotool x11-utils imagemagick
out="$PWD/output/$(date +%y%m%d-%H%M%S)-desktop"
mkdir -p "$out"
export TMPDIR="$out"
app=$(flatpak info --user --show-location dev.embodied.terminal//stable)
/usr/bin/python3 -B test/ubuntu/preview.py
/usr/bin/python3 -B test/ubuntu/ssh.py "$app/files/share/ghostty/host/ghostty" "$out"
GDK_BACKEND=x11 LC_ALL=C.UTF-8 xvfb-run -a -s "-screen 0 1700x1050x24" \
  dbus-run-session -- /usr/bin/python3 -Bu test/ubuntu/desktop.py dev.embodied.terminal//stable "$out"
```

For the native package, skip the `flatpak info` command and pass `/usr/bin/embodied-terminal` as the first argument to both test scripts instead of the host wrapper and the Flatpak ID.

The SSH tests start disposable servers on loopback with temporary keys. The desktop test uses a private X server, sends real mouse and keyboard events, checks accessibility labels, compares uploaded bytes and saves screenshots in the output directory. Use a private session bus so unrelated applications cannot skew the idle checks. These check Flatpak host command counts using only message headers. The test requires the specified display size and English interface. The inventory below records the starting point and the broader manual test matrix.

If you test a separate Flatpak installation, start its own session bus with a private `XDG_RUNTIME_DIR` and set `FLATPAK_USER_DIR` before starting that bus. The Flatpak portal needs to see the same installation as the terminal to launch the image decoder.

## Reference and baseline

The reference is macOS at `b4a63ef44`, fourteen commits after v0.1.1. This is a behavior inventory and acceptance plan. The baseline below is historical, before the Linux port. Passing an action dispatch check alone does not establish UI parity.

The Ubuntu 24.04.3 test machine has GTK 4.14 and libadwaita 1.5. The tree requires 4.18 and 1.7. Use the GNOME 50 Flatpak runtime for Ubuntu 24.04. Keep the PTY, SSH executable, aliases, keys, agent and control sockets on the host. Keep the desktop UI in GTK and reuse the Zig terminal core.

At baseline the release build and 88 filtered Zig tests passed with Zig 0.17.1 and the Flatpak host permission. On an isolated X11 desktop, two editable labels, focus, the default TERM, local drops and SSH labels worked. Two loopback OpenSSH servers confirmed direct, ProxyJump and delegated logins. Copying PNG, MP4, Markdown, Swift, display math and an SSH path produced no preview. Dropping on SSH pasted the local path. These negative checks must become positive tests.

## Feature checklist and order of work

### 1. Pane identity and SSH

- Per-split machine badge, alias as entered without username, local indicator after exit, tooltip, truncation, theme, dimming and divider. Keep the display alias distinct from the final transfer destination.
- Temporary independent pane label. Edit inline or from the context menu. Trim, save with Return or blur, revert with Escape, clear with blank, return focus. Keep labels across moves and disconnects. Discard on close, including undo.
- Bash, zsh, fish, Elvish and Nushell integration. Preserve existing SSH definitions and explicit terminal types. Default to `xterm-256color`. Support optional environment forwarding, `xterm-ghostty` terminfo installation on eligible PTYs, cache management, fallback and mouse, keyboard, cursor and alternate-screen cleanup on disconnect.
- `+ssh --reconnect` supports named or generated tmux sessions, bounded retry delay, interrupt and reattachment without recreating a lost session. Reconnect alone grants no file transfer.
- Per-pane registration, unique session ID, process ownership, foreground PTY and live process checks. Bind shell PID and directory reports to that session. Reject stale, malformed, ambiguous and cross-pane data.
- Direct aliases, user and port options, ProxyJump and a literal delegated SSH RemoteCommand. Reuse the exact authenticated control sockets on both hops. Require SFTP on the final host. Never switch to a new connection on socket loss. Skip unconfirmed automatic previews and explain blocked uploads. Scripted routes and manually nested SSH are unsupported.
- Resolve the current Linux remote shell directory through procfs. Offer copyable session-specific bash, zsh and fish directory tracking commands. Keep the last confirmed shell directory distinct from the last upload directory.

**Acceptance** — Use two panes and two servers with different contents at the same path. Verify destination by bytes and port. Exercise suspend, exit, rapid reconnect, missing SFTP, stale reports, nested SSH, disconnected sockets, unavailable procfs and a changed directory.

### 2. Clipboard, links and settings

- Default on, persistent opt-out. Ignore old content at startup and on re-enable. Consume delayed new content once. Prefer a single file over accompanying text. Ignore multiple files and ordinary prose. Keep terminal selection and normal copy behavior.
- Accept literal absolute, home-relative, bare and relative paths, spaces, punctuation, Unicode, matching quotes, backticks and fenced selections. Reject control characters, paths over 4096 bytes, directories, multi-line paths, foreign URL hosts and scp-style paths. A copied local file URL stays local. Resolve relative paths from the focused pane, with a shell-only local process fallback.
- Resolve remote clipboard text only in the active window and focused SSH pane. Invalidate stale results on clipboard, pane, window or session changes. Never guess a local file for a failed SSH lookup.
- Click a supported OSC 8 file link in its source pane, including a first click. Handle percent escaping, localhost, fragments and literal line or column suffixes. Distinguish a click from a drag or changed link. Reject misleading controls, executable targets, credentials, queries and foreign authorities. Preserve normal web links, paste and selection. Explicit previews remain available with automatic preview off.
- Search and add types, normalize case and leading dot, reject invalid or duplicate extensions, offer compatible renderers only, persist choices and dismiss stale previews. Apply the same rules locally and remotely. Text-like system types may be recognized separately. Unknown custom types start disabled until set to text.

**Acceptance** — Run identical parsing vectors through both source types. Test launch and re-enable, delayed delivery, selection copy, permitted OSC 52, rapid focus changes, invalid links, multi-file copies, restart and all renderer overrides.

### 3. Compact and expanded previews

- One non-activating card near the pointer or click, constrained to available space. Show filename, origin, loading and failure states. Expand by clicking content or button, shrink, close and cancel. Expanded file previews offer Save a Copy using original bytes and staged writes. A standalone formula has no source file to save.
- Image fit, actual pixels, percentage, zoom buttons and shortcuts, pointer-anchored zoom, pinch, double-click, scrolling and drag panning. Preserve orientation, high-DPI scale and animated GIFs.
- Loop video automatically. Preserve playback when expanding, expose controls, pause, seek and resume. Remote video uses a stable open SFTP handle, bounded range cache and paced read-ahead. Stop reads on close. Save the full video separately. Audio has playback controls. PDFs scroll vertically across page boundaries and retain the reading position when expanded.
- Selectable, scrollable UTF-8 text. Reject NUL and invalid encodings. Highlight explicit code languages with adaptive colors and show source line numbers when expanded. Preserve empty lines, wrapping, CRLF and Unicode. Skip coloring above 32 KiB per block. Markdown budgets 32 blocks and 128 KiB total highlighting.
- Render Markdown headings, emphasis, lists, quotes, inline and fenced code, safe links, aligned tables including empty cells, and readable large tables. Render inline `$…$`, display `$$…$$` and `\\[…\\]` formulas in Markdown and as complete clipboard formulas. Preserve unsupported Markdown math as source. Ignore currency, escaped delimiters, code and link destinations. Support light and dark appearances.
- Use private temporary storage, release it on replacement or close, bound reads, cancel outstanding work and report explicit operation failures. Ordinary clipboard misses stay quiet.

| Default renderer | Built-in extensions or names | Limits and alternatives |
| --- | --- | --- |
| Image | png jpg jpeg gif webp heic tif tiff bmp | Remote 100 MiB, can disable |
| Video | mp4 mov m4v | Stream remotely without the 100 MiB cap, can disable |
| Audio | mp3 wav m4a aiff | Remote 100 MiB, can disable |
| PDF | pdf | Remote 100 MiB, can disable |
| Markdown | md markdown | 4 MiB, can switch to text |
| Text | conf csv log mdx svelte txt vue zig | 1 MiB, can disable |
| Text filenames | README Makefile Dockerfile LICENSE CHANGELOG .gitignore | Case insensitive, 1 MiB |
| Code | 74 extensions in the table below | 1 MiB, can switch to text or disable |

The macOS rules define 101 built-in extensions. The following 42 highlighter mappings are part of the contract.

| Language | Extensions | Language | Extensions |
| --- | --- | --- | --- |
| bash | sh bash zsh | julia | jl |
| c | c h | kotlin | kt kts |
| cpp | cc cpp cxx c++ hh hpp hxx | latex | tex sty |
| python | py pyw | less | less |
| applescript | applescript | lua | lua |
| awk | awk | nix | nix |
| clojure | clj cljs | objectivec | mm |
| csharp | cs | ocaml | ml mli |
| css | css | perl | pl pm |
| dart | dart | php | php |
| diff | diff patch | protobuf | proto |
| elixir | ex exs | r | r |
| erlang | erl | ruby | rb |
| fortran | f f90 | rust | rs |
| go | go | scala | scala sbt |
| graphql | graphql gql | scss | scss |
| haskell | hs | sql | sql |
| ini | ini toml | swift | swift |
| java | java | typescript | ts tsx mts cts |
| javascript | js mjs cjs jsx | xml | xml html htm xhtml |
| json | json jsonc | yaml | yaml yml |

**Acceptance** — Exercise all extensions and names, the byte immediately below and above each cap, malformed bytes, orientation, animated images, light and dark modes, original-file hashes, seek near EOF in a video over 100 MiB, cancellation and cleanup. Compare visible text and controls at fractional scaling and near screen edges.

### 4. Uploads

- Drop one or more regular files on the selected SSH pane or its title, or open Upload Files from the context menu. Show the destination on hover. The bypass modifier preserves ordinary path insertion. Preserve local drops and internal split dragging.
- Confirm the final host and filenames. Prefill current remote directory, retain manual edits, show current, remembered, custom or unavailable state. Support absolute paths, home shortcut and relative paths with a known base.
- Tab or Complete Path queries remote folders. Sort results, follow directory symlinks, include hidden entries on explicit dot, limit scanning to 20,000 entries, complete unique matches, select with arrows and Return or click, dismiss with Escape.
- Validate the session and destination, stream each file to a private temporary name, publish without replacement and use numbered duplicates such as `run 2.txt`. Show progress, stop, clean up, retain successes, retry remaining, show results and copy newline-separated remote paths.

**Acceptance** — Verify byte hashes on the final server, unchanged existing files, Unicode names with spaces and brackets, same-name races, unwritable folders, disconnect during upload, cancellation, retry and copied results. Check no local path leaks into the remote prompt on a blocked upload.

### 5. Desktop integration, distribution and updates

- Use Embodied Terminal branding, desktop identity, icons, title fallback, notifications, prompts and launcher. About shows project description, version, build, commit, release, project and upstream links. Keep the upstream credits and third-party notices.
- Provide a repeatable local build, installation, upgrade and rollback path. Keep development and release identities separate. Provide signed updates through the Linux package channel, with explicit checks, independent update UI, available and current states, download preferences and safe restart. Only enable install where a verified release source exists. The macOS reference uses Sparkle with a signed GitHub feed and DMG.
- Preserve English and Chinese instructions. Add Linux build, test, identity and packaging checks. Keep macOS tests for shared changes. Documentation-only edits can skip builds.

**Acceptance** — Start from a clean user profile, install alongside upstream Ghostty, test upgrades and retained configuration, inspect launcher and About links, reject corrupted updates, verify no feed in unconfigured builds, and test cancel, retry and restart.

### 6. Inherited terminal and macOS desktop behavior

The fork inherits Ghostty. Reuse working core and GTK behavior and explicitly test differences. The binding registry has 88 names including platform-specific and diagnostic actions. `ghostty +list-actions --docs` enumerates them.

| Area | Capability and test scope |
| --- | --- |
| Terminal | Local PTYs, shells and commands, environment, startup input, CWD inheritance, exit and running-process confirmation, VT control sequences, alternate screen, scrollback, prompts, progress and inline graphics |
| Rendering | Accelerated drawing, Unicode, fallback fonts, ligatures, styles, size and zoom, contrast, themes, palette, cursor, background images, opacity, blur, shaders, scale changes and renderer failures |
| Input | Keyboard protocols, remapping, key sequences and tables, IME, mouse reporting and capture, focus follows mouse, cursor positioning, drag selection, selection adjustment, word and line selection |
| Clipboard | Copy text, links, titles and formatted selections, paste, clipboard permissions, bracketed paste, OSC 52, selection notifications, safe link handling, drag and drop |
| History | Scroll by page, line, fraction, row or selection, jump to prompts, search and navigate matches with counts, search selection, write selection, screen or scrollback to a file, export terminal I/O |
| Layout | New, close, focus, rearrange and resize windows, tabs and directional splits, tab movement between windows, other and right tab close modes, equalization, zoom, titles, read-only mode, fullscreen, maximize, minimize, default sizing and initial placement |
| Commands | Command palette, custom entries and jumps, shortcuts and global hotkeys, quick terminal with positioning and auto-hide, terminal inspector, clear and reset, open, validate and reload config, errors, shell integration, bells, notifications and progress |
| CLI | Version, help, lists of fonts, keys, themes, colors and actions, SSH and cache, edit, show, explain and validate config, font face, crash reports, boo, new window, new tab and quick-terminal IPC |
| Window lifecycle | Close all with confirmation, hide and show all, raise, float with default, opacity toggle, step resizing, timed undo and redo of windows, tabs and splits, restore geometry, layout and directories without temporary titles |
| Desktop | Services for opening directories, default terminal registration, launcher actions, executable confirmation, badge and notification activation, custom icons, file handling and accessibility |
| Automation | AppleScript and Shortcuts expose permission-controlled window, tab and terminal discovery, creation, selection, split, close, focus, configuration, title, directory, selected, visible and complete text, keyboard, mouse, input, action, palette, quick terminal and quit. Use desktop-native IPC for comparable workflows. |
| Platform features | Secure keyboard entry, automatic password indication, Option as Alt, app visibility, Dock styles, custom icon tints, titlebar and window controls, shadow, notch, fullscreen spaces, color space, font thickening, vsync and display selection depend on OS services. Document unavailable capabilities and never claim system-wide protection without an OS guarantee. |

The macOS action dispatcher handles 63 top-level cases. At baseline GTK explicitly leaves 12 unimplemented — `secure_input`, `close_all_windows`, `float_window`, `toggle_visibility`, `toggle_background_opacity`, `render_inspector`, `renderer_health`, `color_change`, `reset_window_size`, `check_for_updates`, `undo` and `redo`. It ignores `selection_changed` and declines `ssh_pwd`. Check the actual UI as well as dispatch. At baseline quick terminal required layer shell.

## Release checks

1. Run filtered Zig tests for SSH and action ABI, then the full suite, format checks, Linux helper tests and both Debug and Release builds. Run macOS CI on Apple hardware for shared edits.
2. Use the eight macOS terminal preview and SSH suites as behavior fixtures. Exercise a real SFTP subsystem and two disposable loopback servers. Include malformed, slow, interrupted and changing files. Verify every route by content, independent of the badge.
3. Exercise real GTK windows with keyboard, mouse, clipboard, drags, accessibility and screenshots. Repeat on GNOME Wayland and X11, light and dark, normal and high DPI, with and without accelerated rendering. Verify tab switch, split focus and unchanged shell input.
4. Run a user journey from install through SSH, preview, zoom, save, upload, copy, disconnect, relaunch and upgrade. Record each pass, failure and untested platform separately.
