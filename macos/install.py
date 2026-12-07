#!/usr/bin/env python3
"""Build and install Embodied Terminal at its permanent macOS application path."""

import argparse
import ctypes
import fcntl
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time


MACOS_DIR = Path(__file__).resolve().parent
DESTINATION = Path("/Applications/Embodied Terminal.app")
BUNDLE_ID = "dev.embodied.terminal"
LEGACY_DESTINATION = Path("/Applications/Embodied Ghostty.app")
LEGACY_BUNDLE_ID = "dev.embodied.ghostty"
APP_SUPPORT = Path.home() / "Library/Application Support"


def installation():
    # Keep the bundle path and identity of an existing installation so its
    # Dock bookmark and locally granted permissions survive the upgrade.
    if not DESTINATION.exists() and LEGACY_DESTINATION.exists():
        return LEGACY_DESTINATION, LEGACY_BUNDLE_ID
    return DESTINATION, BUNDLE_ID


def bundle_identifier(app):
    with (app / "Contents/Info.plist").open("rb") as info:
        return plistlib.load(info)["CFBundleIdentifier"]


def require_installed_app_stopped(destination):
    executable = str(destination / "Contents/MacOS/ghostty")
    processes = subprocess.check_output(["/bin/ps", "-axo", "comm="], text=True)
    mappings = subprocess.run(
        ["/usr/sbin/lsof", "-nP", "-c", "ghostty", "-d", "txt", "-Fn"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False,
    ).stdout
    if executable in (path.strip() for path in processes.splitlines()) or "n" + executable in mappings.splitlines():
        raise RuntimeError(f"Quit the copy at {destination} before installing an update.")


def apple_development_identity():
    output = subprocess.check_output(
        ["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"], text=True)
    identities = re.findall(r'\b([0-9A-F]{40}) "Apple Development:', output)
    if len(identities) != 1:
        raise RuntimeError("Specify --identity when there is no unique Apple Development identity.")
    return identities[0]


def build(legacy, products):
    derived_data = MACOS_DIR / "build/embodied-terminal-installer"
    subprocess.run(["zig", "build", "-Demit-macos-app=false", "-Doptimize=ReleaseFast"],
                   cwd=MACOS_DIR.parent, check=True)
    command = [str(MACOS_DIR / "build.nu"), "--configuration", "ReleaseLocal",
               "--build-dir", str(products), "--derived-data-dir", str(derived_data)]
    if legacy:
        command.append("--legacy-install")
    subprocess.run(command, check=True)
    return products / "ReleaseLocal" / DESTINATION.name


def verify(app):
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True)


def sign_app(app, identity):
    sparkle = app / "Contents/Frameworks/Sparkle.framework"
    code = []
    if sparkle.is_dir():
        version = sparkle / "Versions/Current"
        code.extend([version / "Autoupdate", version / "Updater.app"])
        code.extend(sorted((version / "XPCServices").glob("*.xpc")))
        code.append(sparkle)
    code.extend(sorted((app / "Contents/PlugIns").glob("*.plugin")))
    code.append(app)
    for item in code:
        if item.exists():
            subprocess.run(
                ["/usr/bin/codesign", "--force", "--sign", identity, "--timestamp=none",
                 "--preserve-metadata=identifier,entitlements,flags,runtime", str(item)],
                check=True,
            )


def exchange_directories(first, second):
    exchange = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True).renameatx_np
    exchange.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    exchange.restype = ctypes.c_int
    at_fdcwd = -2
    rename_swap = 2
    if exchange(at_fdcwd, os.fsencode(first), at_fdcwd, os.fsencode(second), rename_swap) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(second))


def install(source, signing_identity, destination, identity, support):
    if source.is_symlink() or bundle_identifier(source) != identity:
        raise RuntimeError(f"The build must have bundle identifier {identity}.")
    if destination.is_symlink() or (destination.exists() and bundle_identifier(destination) != identity):
        raise RuntimeError(f"{destination} is not the expected Embodied Terminal installation.")
    if (source / "Contents/Resources/Ghostty.icns").exists():
        raise RuntimeError("Build in a fresh products directory before installing this version.")
    verify(source)

    staging = Path(tempfile.mkdtemp(prefix=".embodied-terminal-install-", dir=destination.parent))
    candidate = staging / destination.name
    keep_staging = False
    try:
        subprocess.run(["/usr/bin/ditto", str(source), str(candidate)], check=True)
        sign_app(candidate, signing_identity)
        verify(candidate)
        require_installed_app_stopped(destination)
        if not destination.exists():
            candidate.rename(destination)
            return

        backup_dir = support / "Installation Backups" / (time.strftime("%Y%m%d-%H%M%S") + ".noindex")
        backup_dir.mkdir(parents=True, mode=0o700)
        backup = backup_dir / destination.name
        # Keep the outer .app directory in place so existing Dock aliases and
        # bookmarks continue to resolve to the same filesystem object.
        exchange_directories(candidate / "Contents", destination / "Contents")
        keep_staging = True
        try:
            verify(destination)
            candidate.rename(backup)
        except BaseException:
            exchange_directories(candidate / "Contents", destination / "Contents")
            keep_staging = False
            raise
        keep_staging = False
        print(f"Previous version: {backup}", flush=True)
    finally:
        if not keep_staging:
            shutil.rmtree(staging)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, help="Install an existing ReleaseLocal build without rebuilding.")
    parser.add_argument("--identity", help="Code-signing identity for this Mac. Uses its sole Apple Development identity by default.")
    options = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("Installation is available on macOS.")
    try:
        destination, identity = installation()
        support = APP_SUPPORT / destination.stem
        support.mkdir(parents=True, exist_ok=True)
        with (support / "installation.lock").open("a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise RuntimeError("An Embodied Terminal installation is already in progress.") from error
            require_installed_app_stopped(destination)
            signing_identity = options.identity or apple_development_identity()
            if options.app:
                install(options.app, signing_identity, destination, identity, support)
            else:
                products_root = MACOS_DIR / "build"
                products_root.mkdir(exist_ok=True)
                with tempfile.TemporaryDirectory(prefix="install-products-", dir=products_root) as products:
                    source = build(identity == LEGACY_BUNDLE_ID, Path(products))
                    install(source, signing_identity, destination, identity, support)
    except (OSError, KeyError, RuntimeError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Installation failed: {error}\n")
    print(f"Installed: {destination}", flush=True)


if __name__ == "__main__":
    main()
