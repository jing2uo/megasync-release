#!/usr/bin/env bash
# Bundle MEGAsync (MEGA's Debian_testing .deb) with the Debian sid Qt it was
# built against into a tarball that runs on org.freedesktop.Platform//26.08.
#
# Why: MEGAsync calls Qt private API (QHighDpiScaling, QWindowSystemInterface),
# so it only works with the exact Qt it was built for (the .deb pins
# qt6-base-private-abi (= x.y.z)). A runtime Qt of any other version crashes at
# QGuiApplication::screenAdded. Debian sid ships the Qt that MEGA's
# Debian_testing build pins, so we take both from there and leave out every
# library the freedesktop runtime already has.
#
# Runs as root in ghcr.io/flatpark/ci:build (Debian sid + flatpak).
# Output: out/megasync-<version>-<arch>.tar.zst
set -euo pipefail

RUNTIME=org.freedesktop.Platform//26.08
MEGA_REPO=https://mega.nz/linux/repo/Debian_testing

here="$(cd "$(dirname "$0")" && pwd)"
out="$here/out"
stage="$here/stage/megasync"
rm -rf "$here/stage" "$out"
mkdir -p "$stage"/{bin,lib,plugins,qml,licenses} "$out"

case "$(dpkg --print-architecture)" in
  amd64) arch=x86_64; triplet=x86_64-linux-gnu ;;
  arm64) arch=aarch64; triplet=aarch64-linux-gnu ;;
  *) echo "unsupported arch" >&2; exit 1 ;;
esac

log() { printf '\n== %s\n' "$*"; }

# ---------------------------------------------------------------- install
log "install megasync from $MEGA_REPO"
curl -fsSL "$MEGA_REPO/Release.key" | gpg --dearmor > /usr/share/keyrings/mega.gpg
echo "deb [signed-by=/usr/share/keyrings/mega.gpg] $MEGA_REPO/ ./" > /etc/apt/sources.list.d/mega.list
apt-get update
# If sid's Qt has moved past the version MEGA pinned, this fails: that is the
# guard against shipping a bundle that crashes on start.
# qt6-wayland: megasync's Depends leave it out, so without it the bundle has
# no Wayland platform plugin and only runs through XWayland.
apt-get install -y --no-install-recommends megasync qt6-wayland
version="$(dpkg-query -W -f='${Version}' megasync)"
qtver="$(dpkg-query -W -f='${Version}' libqt6core6t64 2>/dev/null || dpkg-query -W -f='${Version}' libqt6core6)"
echo "megasync $version, Qt $qtver"

# ---------------------------------------------------------------- runtime soname list
log "list $RUNTIME libraries"
flatpak remote-add --if-not-exists --system flathub https://dl.flathub.org/repo/flathub.flatpakrepo
flatpak install --system -y --noninteractive flathub "$RUNTIME"
rt="$(flatpak info --system --show-location "$RUNTIME")/files"
# Every file name under the runtime's lib dirs: a dependency whose soname is
# here comes from the runtime, not the bundle.
find "$rt/lib" "$rt/lib/$triplet" -maxdepth 1 \( -type f -o -type l \) -printf '%f\n' | sort -u > "$here/stage/runtime-libs.txt"
# Provided by the GL extension / host, never bundle.
never='^(ld-linux.*|libc|libm|libdl|libpthread|librt|libutil|libresolv|libstdc\+\+|libgcc_s|libGL|libGLX|libGLdispatch|libEGL|libOpenGL|libGLES.*|libgbm|libdrm.*|libvulkan|libwayland-.*|libX.*|libxcb.*|libxkbcommon.*|libfontconfig|libfreetype|libharfbuzz.*|libglib-2\.0|libgobject-2\.0|libgio-2\.0|libgmodule-2\.0|libdbus-1|libz|libsystemd|libudev)\.so'

# ---------------------------------------------------------------- copy payload
log "copy megasync"
install -m755 /usr/bin/megasync "$stage/bin/megasync.bin"
# Helper executables megasync spawns from its own directory
# (mega-desktop-app-gfxworker for thumbnails, ...).
dpkg -L megasync | grep '^/usr/bin/' | grep -vx /usr/bin/megasync | while read -r f; do
  [ -f "$f" ] && install -m755 "$f" "$stage/bin/" && echo "  bin: $(basename "$f")"
done
cp -a /opt/megasync/lib/. "$stage/lib/"
mkdir -p "$stage/share"
cp -a /usr/share/megasync "$stage/share/" 2>/dev/null || true
cp -a /usr/share/icons "$stage/share/" 2>/dev/null || true
cp /usr/share/applications/megasync.desktop "$stage/share/" 2>/dev/null || true

log "copy Qt plugins and QML modules from installed Qt packages"
qtdir=/usr/lib/$triplet/qt6
# Every installed Qt package's plugins and qml files (the .deb's Depends pull
# in exactly the QML modules and plugin packages MEGAsync uses).
dpkg-query -W -f='${Package}\n' | grep -E '^(libqt6|qt6-|qml6-module-)' | while read -r pkg; do
  dpkg -L "$pkg" | while read -r f; do
    [ -f "$f" ] || continue
    case "$f" in
      "$qtdir/plugins/"*) rel="${f#"$qtdir/plugins/"}"; install -D -m644 "$f" "$stage/plugins/$rel" ;;
      "$qtdir/qml/"*)     rel="${f#"$qtdir/qml/"}";     install -D -m644 "$f" "$stage/qml/$rel" ;;
    esac
  done
  [ -f "/usr/share/doc/$pkg/copyright" ] && install -D -m644 "/usr/share/doc/$pkg/copyright" "$stage/licenses/$pkg.copyright"
done
# Plugins we certainly don't need and that drag in big dependency trees.
rm -rf "$stage/plugins/sqldrivers" "$stage/plugins/printsupport" \
       "$stage/plugins/designer" "$stage/plugins/qmltooling" \
       "$stage/plugins/egldeviceintegrations" "$stage/plugins/generic"
# qt6-wayland also ships the compositor side (server plugins, QML module),
# which pulls in libQt6WaylandCompositor*; a client app never needs it.
rm -rf "$stage/plugins/wayland-graphics-integration-server" "$stage/qml/QtWayland/Compositor"
# Desktop sessions are Wayland or X11; offscreen stays for the smoke test.
rm -f "$stage"/plugins/platforms/libq{eglfs,linuxfb,vnc,vkkhrdisplay,minimalegl}.so

install -m644 /usr/share/doc/megasync/copyright "$stage/licenses/megasync.copyright" 2>/dev/null || true

# ---------------------------------------------------------------- dependency closure
log "resolve shared library closure"
export LD_LIBRARY_PATH="$stage/lib"
want() { # soname -> 0 if it must be bundled
  local so="$1"
  [[ "$so" =~ $never ]] && return 1
  grep -qxF "$so" "$here/stage/runtime-libs.txt" && return 1
  return 0
}
changed=1
while [ "$changed" = 1 ]; do
  changed=0
  while IFS= read -r elf; do
    # Only direct NEEDED entries: a library the runtime provides brings its
    # own dependencies, so following ldd's transitive list would bundle those
    # (e.g. libproxy's backend and its curl/ldap/krb5 tree).
    needed="$(readelf -d "$elf" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')"
    while read -r so _ path _; do
      [ -n "$path" ] && [ "$path" != "not" ] || continue
      [ -e "$stage/lib/$so" ] && continue
      grep -qxF "$so" <<<"$needed" || continue
      want "$so" || continue
      # Copy the real file plus the soname link.
      real="$(readlink -f "$path")"
      cp -n "$real" "$stage/lib/"
      [ "$(basename "$real")" = "$so" ] || ln -sf "$(basename "$real")" "$stage/lib/$so"
      echo "  + $so"
      changed=1
    done < <(ldd "$elf" 2>/dev/null | awk '/=>/ {print $1, $2, $3}')
  done < <(find "$stage" -type f \( -name '*.so*' -o -path '*/bin/*' \) -exec sh -c 'file -b "$1" | grep -q ELF && echo "$1"' _ {} \;)
done

if ls "$stage"/lib/libQt6WaylandCompositor* >/dev/null 2>&1; then
  echo "libQt6WaylandCompositor got bundled; something still depends on it:" >&2
  grep -rl WaylandCompositor "$stage/plugins" "$stage/qml" >&2 || true
  exit 1
fi

# ---------------------------------------------------------------- launcher
cat > "$stage/bin/qt.conf" <<'EOF'
[Paths]
Prefix = ..
Plugins = plugins
QmlImports = qml
EOF
cat > "$stage/bin/megasync" <<'EOF'
#!/bin/sh
# Bundled Qt first; everything else from the freedesktop runtime.
here="$(dirname "$(readlink -f "$0")")"
root="${here%/bin}"
export LD_LIBRARY_PATH="$root/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export QT_PLUGIN_PATH="$root/plugins"
export QML_IMPORT_PATH="$root/qml"
export QML2_IMPORT_PATH="$root/qml"
exec "$here/megasync.bin" "$@"
EOF
chmod 755 "$stage/bin/megasync"
cat > "$stage/BUILDINFO" <<EOF
megasync $version (MEGA Debian_testing)
qt6 $qtver (Debian sid)
runtime $RUNTIME
built $(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

# ---------------------------------------------------------------- smoke test
log "smoke test inside $RUNTIME"
# 1. every ELF resolves against bundle + runtime;
# 2. megasync starts on the offscreen platform and is still alive after 20s
#    (the old failure mode is a SIGSEGV during QApplication init).
cat > "$here/stage/smoke.sh" <<'EOF'
#!/bin/sh
set -u
root="$1"
export LD_LIBRARY_PATH="$root/lib"
fail=0
for f in $(find "$root" -type f \( -name '*.so*' -o -path '*/bin/*' \)); do
  miss="$(ldd "$f" 2>/dev/null | grep 'not found')" || true
  if [ -n "$miss" ]; then echo "MISSING in $f:"; echo "$miss"; fail=1; fi
done
[ "$fail" = 0 ] || exit 1
echo "ldd: all resolved"
export HOME=/tmp/home XDG_CONFIG_HOME=/tmp/home/.config XDG_DATA_HOME=/tmp/home/.local/share XDG_CACHE_HOME=/tmp/home/.cache
mkdir -p "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_CACHE_HOME"
export QT_QPA_PLATFORM=offscreen QT_DEBUG_PLUGINS=0
"$root/bin/megasync" > /tmp/megasync.log 2>&1 &
pid=$!
sleep 20
if kill -0 "$pid" 2>/dev/null; then
  echo "megasync alive after 20s"; kill "$pid"; rc=0
  if grep -q 'Could not execute' /tmp/megasync.log; then echo "a helper executable is missing"; rc=1; fi
else
  wait "$pid"; rc=$?; echo "megasync exited early, rc=$rc"; rc=1
fi
echo "--- megasync log ($(wc -l < /tmp/megasync.log) lines, repeats collapsed)"
sort /tmp/megasync.log | uniq -c | sort -rn | head -60
exit $rc
EOF
chmod 755 "$here/stage/smoke.sh"
flatpak run --system --filesystem="$here/stage" --command=sh "$RUNTIME" \
  "$here/stage/smoke.sh" "$stage" || { echo "smoke test failed"; exit 1; }

# ---------------------------------------------------------------- pack
log "pack"
up="${version%%-*}"
name="megasync-$up-$arch"
tar -C "$here/stage" --owner=0 --group=0 --sort=name -cf - megasync | zstd -19 -T0 > "$out/$name.tar.zst"
( cd "$out" && sha256sum "$name.tar.zst" > "$name.tar.zst.sha256" )
du -sh "$stage" "$out/$name.tar.zst"
echo "version=$up" >> "${GITHUB_OUTPUT:-/dev/null}"
echo "debversion=$version" >> "${GITHUB_OUTPUT:-/dev/null}"
echo "qtversion=$qtver" >> "${GITHUB_OUTPUT:-/dev/null}"
