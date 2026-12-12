# megasync-release

Unofficial, self-contained Linux builds of [MEGAsync](https://github.com/meganz/MEGAsync)
for the [FlatPark](https://github.com/flatpark/flatpark) package
(flatpark/flatpark#898). **Not made or supported by MEGA**; report problems here,
not upstream.

## What it is

MEGAsync 7 uses Qt private API, so it only runs on the exact Qt version it was
built against (its `.deb` pins `qt6-base-private-abi (= x.y.z)`); on any other
Qt it crashes during `QApplication` start-up. This repository takes:

- `megasync` from MEGA's official `Debian_testing` apt repository, unmodified;
- the Qt 6 libraries, plugins and QML modules it pins, from Debian sid;

and packs them into `megasync-<version>-<arch>.tar.zst` that runs on
`org.freedesktop.Platform//26.08`. Libraries the runtime already has (glibc,
libstdc++, Mesa, fontconfig, freetype, Wayland/X11, …) are left out.

The build ([build.sh](build.sh)) runs in `ghcr.io/flatpark/ci:build` on GitHub
Actions for x86_64 and aarch64, then smoke-tests the bundle inside the runtime:
every library must resolve and `megasync` must survive 20 s on the offscreen
platform. If sid's Qt has moved past the version MEGA pinned, `apt` refuses to
install and no release is made.

## Layout

```
megasync/
  bin/megasync      launcher (sets LD_LIBRARY_PATH, QT_PLUGIN_PATH, QML_IMPORT_PATH)
  bin/megasync.bin  MEGA's binary
  bin/qt.conf
  lib/              Qt + what the runtime lacks + MEGA's bundled FFmpeg
  plugins/ qml/     Qt plugins and QML modules
  share/            icons, desktop file, MEGA resources
  licenses/         Debian copyright files of every bundled package
  BUILDINFO         megasync / Qt versions
```

## Licences

MEGAsync is distributed under the [MEGA Limited Code Licence](https://github.com/meganz/MEGAsync/blob/master/LICENCE.md)
(non-commercial distribution permitted; by using it you agree to its terms).
Code © Mega Limited. Qt is LGPL-3.0; the other bundled libraries keep their
own licences, see `licenses/`. The build scripts here are MIT.
