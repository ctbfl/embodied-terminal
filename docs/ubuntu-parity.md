# Embodied Terminal on Ubuntu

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
- Loop video automatically. Preserve playback when expanding, expose controls, pause, seek and resume. Remote video uses a stable open SFTP handle, bounded range cache and paced read-ahead. Stop reads on close. Save the full video separately. Audio has playback controls. PDF supports reading multiple pages.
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

The macOS action dispatcher handles 63 top-level cases. At baseline GTK explicitly leaves 12 unimplemented — `secure_input`, `close_all_windows`, `float_window`, `toggle_visibility`, `toggle_background_opacity`, `render_inspector`, `renderer_health`, `color_change`, `reset_window_size`, `check_for_updates`, `undo` and `redo`. It ignores `selection_changed` and declines `ssh_pwd`. Check the actual UI as well as dispatch. Quick terminal currently requires layer shell and global hotkeys require desktop support.

## Release checks

1. Run filtered Zig tests for SSH and action ABI, then the full suite, format checks, Linux helper tests and both Debug and Release builds. Run macOS CI on Apple hardware for shared edits.
2. Use the eight macOS terminal preview and SSH suites as behavior fixtures. Exercise a real SFTP subsystem and two disposable loopback servers. Include malformed, slow, interrupted and changing files. Verify every route by content, independent of the badge.
3. Exercise real GTK windows with keyboard, mouse, clipboard, drags, accessibility and screenshots. Repeat on GNOME Wayland and X11, light and dark, normal and high DPI, with and without accelerated rendering. Verify tab switch, split focus and unchanged shell input.
4. Run a user journey from install through SSH, preview, zoom, save, upload, copy, disconnect, relaunch and upgrade. Record each pass, failure and untested platform separately.
