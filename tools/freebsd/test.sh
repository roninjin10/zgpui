#!/bin/sh
# Run by the unprivileged CI account inside the FreeBSD guest.
set -eu
[ "$(id -u)" != 0 ]
cd "$HOME"
tar -xf /mnt/zig.tar.xz
export PATH="$HOME/zig-x86_64-freebsd-0.17.1:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
[ "$(zig version)" = 0.17.1 ]
zig env
fc-match 'DejaVu Sans'
mkdir checkout
tar -xf /mnt/source.tar -C checkout
cd checkout
unset DISPLAY WAYLAND_DISPLAY WAYLAND_SOCKET DBUS_SESSION_BUS_ADDRESS
export GPUI_HEADLESS=1
# Run the native Application and check the virtual window's first frame
# before the complete library and consumer suite. No cross target override.
timeout 600 zig build hello_world -j2 --summary all -- --headless
timeout 1200 zig build check test -j2 --summary all
unset GPUI_HEADLESS
timeout 480 /bin/sh tools/freebsd/display.sh --guest-interactions
