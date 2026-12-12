#!/bin/bash
# Run in the target distribution's build environment with a test display.
set -euo pipefail
: "${TMPDIR:?set TMPDIR to the test output directory}"
root=src/apprt/gtk/embodied
mkdir -p "$TMPDIR"/{bin,libexec}
mkdir -p "$TMPDIR/share/ghostty"
ln -sfn "$PWD/$root/fonts" "$TMPDIR/share/ghostty/fonts"
flags=(-std=gnu17 -O2 -Wall -Wextra -Werror -Wno-unused-parameter -Wno-deprecated-declarations
       -ffunction-sections -Wl,--gc-sections)
cc "${flags[@]}" -o "$TMPDIR/libexec/embodied-decoder" "$root/decoder.c" \
    $(pkg-config --cflags --libs glib-2.0 libturbojpeg cairo) -lm
cc "${flags[@]}" -shared -fPIC -Wl,-z,defs -o "$TMPDIR/libexec/libembodied-pdf.so" "$root/pdf.c" \
    $(pkg-config --cflags --libs papers-view-4.0)
cc "${flags[@]}" -o "$TMPDIR/bin/rules-test" test/ubuntu/rules.c "$root/ssh.c" \
    $(pkg-config --cflags --libs libadwaita-1 gtksourceview-5 json-glib-1.0 gio-unix-2.0)
cc "${flags[@]}" -o "$TMPDIR/bin/document-test" test/ubuntu/document.c \
    src/apprt/gtk/{document,embodied}.c "$root"/{rules,image,ssh,media,preview}.c \
    $(pkg-config --cflags --libs libadwaita-1 gtksourceview-5 md4c lasem-0.6 gstreamer-app-1.0 \
        json-glib-1.0 gio-unix-2.0 libsoup-3.0 glycin-gtk4-2 libturbojpeg gmodule-no-export-2.0) -lm
export G_DEBUG=fatal-criticals
"$TMPDIR/bin/rules-test"
"$TMPDIR/bin/document-test"
