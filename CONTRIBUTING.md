# Contributing to Embodied Terminal

Embodied Terminal is maintained as an independent fork of Ghostty. See the
[project README](README.md) for installation and usage on macOS and Linux.

Keep Embodied Terminal features in their own modules so the project can
merge upstream stable releases. The platforms share the Zig terminal core
and expose native controls for previews, SSH transfers and pane titles.

- For macOS, follow the [build instructions](README.md#macos-builds) and the
  [macOS development guide](macos/AGENTS.md).
- For Linux, use the [DEB or Flatpak build](docs/ubuntu-parity.md) and
  [Linux checks](docs/ubuntu-parity.md#run-the-linux-checks). The GTK
  integration lives in `src/apprt/gtk/`.
- For shared changes, describe which platforms you exercised. Use
  `python3 -B test/ubuntu/preview.py` to compare file type and language
  mappings across both clients.

Use fictional SSH aliases and reserved example domains in examples and tests.
Use logs and screenshots that you can share publicly when documenting a bug.

Contributions to Embodied Terminal are made under GPL-3.0-or-later.
Preserve the original notices on code inherited from Ghostty and other
third-party components. See the [license notices](LICENSES/NOTICE.txt).

For changes intended for Ghostty, see the
[upstream contribution guide](https://github.com/ghostty-org/ghostty/blob/main/CONTRIBUTING.md).
