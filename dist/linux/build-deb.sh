#!/bin/bash
# Build on Ubuntu 26.04. All private libraries stay under the app prefix.
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$PWD/output/$(date +%y%m%d-%H%M%S)-deb"
mkdir -p "$out"
export TMPDIR="$out"
export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-$out/zig-global}"
native="$out/native"
stage="$out/stage"
pkg="$out/package"
private="$pkg/usr/lib/embodied-terminal"
arch=$(dpkg --print-architecture)
version=0.1.1~dev.linux11
pkg-config --print-errors --atleast-version=4.18 gtk4
pkg-config --print-errors --atleast-version=1.8 libadwaita-1
pkg-config --print-errors --atleast-version=25.07 poppler-glib

# Ubuntu's Blueprint is too old for builds from a Ghostty checkout.
# Neither the compiler nor the Zig toolchain is part of the package.
fetch() {
    local file=$1 name=${1%.tar.*} url=$2 checksum=$3
    local archive="${SOURCE_CACHE:-$out}/$file"
    if [[ ! -e "$archive" ]]; then
        archive="$out/$file"
        curl -fsSL --retry 3 "$url" -o "$archive"
    fi
    echo "$checksum  $archive" | sha256sum -c -
    mkdir "$out/$name"
    tar -xf "$archive" --strip-components=1 -C "$out/$name"
}

build_meson() {
    local name=$1
    shift
    meson setup "$out/$name-build" "$out/$name" --prefix="$native" --libdir=lib --buildtype=release "$@"
    meson install -C "$out/$name-build"
}
fetch blueprint-compiler-0.20.4.tar.xz \
    https://download.gnome.org/sources/blueprint-compiler/0.20/blueprint-compiler-0.20.4.tar.xz \
    1f1ecc84bcd698902d422f7de83d39229a209dd3016f6d2c3b0ed0ab123f6891
build_meson blueprint-compiler-0.20.4
fetch lasem.tar.gz \
    https://codeload.github.com/LasemProject/lasem/tar.gz/e657038b7f348a91fabd06da192aedef137bd2f2 \
    b97f9c66e95448dbd47f895e56a794457ba3fc75b10d2ceedff17cc644e709f5
build_meson lasem \
    -Dintrospection=disabled -Ddocumentation=disabled -Dviewer=disabled

# Ubuntu's MD4C 0.5.2 shifts cells left when the first cell is empty.
fetch md4c.tar.gz https://codeload.github.com/mity/md4c/tar.gz/refs/tags/v0.6.0 \
    4d151298125a81da3b2efa2e0eed8bdb7a9318569804e4fa4d7a2375ab83ef70
cmake -S "$out/md4c" -B "$out/md4c-build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$native" -DCMAKE_INSTALL_LIBDIR=lib -DBUILD_SHARED_LIBS=ON \
    -DBUILD_HTML_LIBRARY=OFF -DBUILD_MD2HTML_EXECUTABLE=OFF
cmake --build "$out/md4c-build" --target install

# Build the same private Papers reader as the Flatpak. The Ubuntu 26.04
# library retains a document and its page cache after closing the view.
fetch papers-50.3.tar.xz https://download.gnome.org/sources/papers/50/papers-50.3.tar.xz \
    3ed2b22d4894351f02441e8688a0603b651226bfd510129f952780035e3ad24a
patch -d "$out/papers-50.3" -p1 <dist/linux/papers-lifetime.patch
export PATH="$native/bin:$PATH"
# The PDF backend path is compiled into libppsdocument. Use its installed
# location at runtime and relocate only the build-time pkg-config files.
prefix=/usr/lib/embodied-terminal
meson setup "$out/papers-build" "$out/papers-50.3" --prefix="$prefix" --libdir=lib --buildtype=release \
    -Dshell=false -Dpreviewer=false -Dthumbnailer=false -Dnautilus=false \
    -Dcomics=disabled -Ddjvu=disabled -Dtiff=disabled -Dpdf=enabled \
    -Dtests=false -Dfile_tests=false -Ddocumentation=false -Duser_doc=false \
    -Dintrospection=disabled -Dsysprof=disabled -Dkeyring=disabled \
    -Dgtk_unix_print=disabled -Dspell_check=disabled
meson install -C "$out/papers-build" --destdir "$out/papers-stage"
papers="$out/papers-stage$prefix"
for pc in "$papers"/lib/pkgconfig/papers-*.pc; do
    sed "s|^prefix=.*|prefix=$papers|" "$pc" >"$native/lib/pkgconfig/$(basename "$pc")"
done

export PKG_CONFIG_PATH="$native/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
# Ubuntu pkgconf includes private Kerberos headers via libsoup and Poppler.
# Zig accepts -I but rejects a separate -isystem token. Keep the correction
# inside this build and retain the distribution's include paths.
for pc in mit-krb5 mit-krb5-gssapi; do
    if pkg-config --exists "$pc"; then
        sed 's/-isystem /-I/g' "$(pkg-config --variable=pcfiledir "$pc")/$pc.pc" >"$native/lib/pkgconfig/$pc.pc"
    fi
done
zig build -Doptimize=ReleaseFast -Dcpu=baseline -Dflatpak=false -Dstrip=true \
    -Dversion-string=0.1.1-dev.linux -Dinstalled-exe-path=/usr/bin/embodied-terminal \
    -Demit-docs=false -fno-sys=oniguruma \
    --prefix "$stage" --cache-dir "${ZIG_LOCAL_CACHE_DIR:-$out/zig-cache}" "$@"

# Keep Ghostty's resource discovery and shell integration relative to its
# executable. Do not claim /usr/bin/ghostty or its system data directories.
mkdir -p "$pkg"/{DEBIAN,usr/bin,usr/share} "$private"/{bin,lib,share}
install -Dm755 "$stage/libexec/libembodied-pdf.so" "$private/libexec/libembodied-pdf.so"
install -Dm755 "$stage/libexec/embodied-decoder" "$private/libexec/embodied-decoder"
install -m755 "$stage/bin/ghostty" "$private/bin/ghostty"
ln -s ../lib/embodied-terminal/bin/ghostty "$pkg/usr/bin/embodied-terminal"
install -m644 "$native/lib/liblasem-0.6.so.0" "$native/lib/libmd4c.so.0" "$private/lib/"
cp -a "$papers/lib/papers" "$private/lib/"
install -m644 "$papers"/lib/libpps{view-4.0.so.5,document-4.0.so.6} "$private/lib/"
patchelf --set-rpath '$ORIGIN/../lib' "$private/libexec/libembodied-pdf.so"
patchelf --set-rpath '$ORIGIN' "$private/lib/libppsview-4.0.so.5"
patchelf --set-rpath '$ORIGIN/../lib' "$private/bin/ghostty"
cp -a "$stage/share"/{ghostty,terminfo} "$private/share/"
cp -a "$stage/share"/{applications,dbus-1,gtksourceview-5,icons,metainfo} "$pkg/usr/share/"
if [[ -d "$stage/lib/systemd" ]]; then
    cp -a "$stage/lib/systemd" "$pkg/usr/lib/"
else
    cp -a "$stage/share/systemd" "$pkg/usr/lib/"
fi
doc="$pkg/usr/share/doc/embodied-terminal"
install -Dm644 LICENSE "$doc/copyright"
install -m644 "$out/papers-50.3/COPYING" "$doc/COPYING.papers"
install -m644 "$out/md4c/LICENSE.md" "$doc/LICENSE.md4c"
install -m644 "$out/lasem/COPYING" "$doc/COPYING.lasem"
install -m644 "$out/lasem/itex2mml/COPYING.itex2MML" "$doc/"
cat >"$pkg/DEBIAN/control" <<CONTROL
Package: embodied-terminal
Version: $version
Architecture: $arch
Section: x11
Priority: optional
Maintainer: Embodied Terminal contributors <embodied-terminal@users.noreply.github.com>
Installed-Size: $(du -sk "$pkg/usr" | cut -f1)
Depends: libc6 (>= 2.43), libgtk-4-1 (>= 4.18), libpango-1.0-0 (>= 1.56),
 libadwaita-1-0 (>= 1.8),
 libgtk4-layer-shell0, libgtksourceview-5-0, libxml2-16,
 libegl1, libx11-6, libwayland-client0, libjson-glib-1.0-0, libsoup-3.0-0,
 libglycin-gtk4-2-0, glycin-loaders, libturbojpeg0,
 libpoppler-glib8t64, libexempi8,
 libgstreamer1.0-0, libgstreamer-plugins-base1.0-0,
 gstreamer1.0-gtk4, gstreamer1.0-plugins-base, gstreamer1.0-plugins-good,
 openssh-client, procps
Recommends: gstreamer1.0-libav, gstreamer1.0-plugins-bad
Description: Embodied Terminal for Linux
 GTK terminal with split panes, local and SSH previews and file transfers.
CONTROL
dpkg-deb --root-owner-group --build "$pkg" "$out/embodied-terminal_${version}_$arch.deb"
