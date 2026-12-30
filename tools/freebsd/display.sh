#!/bin/sh
# Unprivileged guest only. Give the window test a fresh cookie and an
# isolated, TCP-disabled Xvfb. Never attach it to a pre-existing display.
set -eu
[ "$(uname -s)" = FreeBSD ] && [ "$(id -u)" != 0 ] || exit 1
[ -z "${DISPLAY-}${WAYLAND_DISPLAY-}${WAYLAND_SOCKET-}${DBUS_SESSION_BUS_ADDRESS-}" ] || exit 1
umask 077
tmp=$(mktemp -d /tmp/zgpui-linux-XXXXXXXX)
server=
cleanup() {
    if [ -n "$server" ]; then
        kill "$server" 2>/dev/null || :
        wait "$server" 2>/dev/null || :
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
mkdir "$tmp/home" "$tmp/runtime"
library=/usr/local/lib/libwgpu_native.so
[ -f "$library" ]
set -- /usr/local/share/vulkan/icd.d/lvp_icd*.json
[ "$#" = 1 ] && [ -f "$1" ] || { echo "Expected the Mesa lavapipe ICD"; exit 1; }
icd=$1
echo "FreeBSD X11 fixture using $library and $icd"
zig test -j2 --test-filter 'FreeBSD isolated Xvfb' --test-no-exec \
    -femit-bin="$tmp/integration" -lc -lpthread -L/usr/local/lib \
    -lX11 -lX11-xcb -lxcb -lxcb-dri3 -lXi -lXext -lXcursor -lXrandr \
    -lxkbcommon -lxkbcommon-x11 -lwayland-client -lwayland-cursor \
    --dep zafi -Mroot=src/linux_native.zig --dep zafi_options \
    -Mzafi=vendor/zafi/src/root.zig -Mzafi_options=src/linux_native/zafi_options.zig

cd "$tmp"
export HOME="$tmp/home" XDG_RUNTIME_DIR="$tmp/runtime"
export DISPLAY=:97 XAUTHORITY="$tmp/authority"
[ ! -e /tmp/.X97-lock ] && [ ! -e /tmp/.X11-unix/X97 ] || exit 1
touch "$XAUTHORITY"
cookie=$(openssl rand -hex 16)
xauth -q add "$DISPLAY" MIT-MAGIC-COOKIE-1 "$cookie"
Xvfb "$DISPLAY" -auth "$XAUTHORITY" -screen 0 1280x800x24 -nolisten tcp -noreset &
server=$!
attempt=0
until xdpyinfo >/dev/null 2>&1; do
    kill -0 "$server"
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 100 ]; then
        echo "Private Xvfb did not start"
        exit 1
    fi
    sleep 0.1
done
kill -0 "$server"
status=0
env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$HOME" LANG=C.UTF-8 \
    XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" DISPLAY="$DISPLAY" XAUTHORITY="$XAUTHORITY" \
    GPUI_TEST_COMPOSITOR=X11 GPUI_TEST_ISOLATED_DISPLAY="$DISPLAY" \
    ZGPUI_NATIVE_SANDBOX="$tmp" ZGPUI_WGPU_LIBRARY="$library" \
    LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=llvmpipe \
    VK_DRIVER_FILES="$icd" VK_ICD_FILENAMES="$icd" \
    timeout 120 "$tmp/integration" > "$tmp/result" 2>&1 || status=$?
cat "$tmp/result"
[ "$status" = 0 ]
grep -q 'ZGPUI_FREEBSD_X11_PASS' "$tmp/result"
