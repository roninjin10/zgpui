# Linux AT-SPI2 checks

Use Zig 0.17.1. These checks run from the checkout root. The native test
needs Linux, dynamic libc, libdbus-1.so.3 and dbus-daemon. It does not need
X11, a compositor, a desktop session, a screen reader or an AT-SPI daemon.

The portable suite runs the X11 and Wayland hooks against synthetic service
state. The two cross-target commands also check the native transport.

```sh
zig test src/linux_accessibility.zig -j2
zig test src/linux_accessibility.zig -j2 -lc -target x86_64-linux-gnu -fno-emit-bin
zig test src/linux_accessibility.zig -j2 -lc -target aarch64-linux-gnu -fno-emit-bin
zig fmt --check src/linux_accessibility.zig src/linux_accessibility
```

Run the following in a disposable Linux CI job. The opt-in address must
point to the new socket. Keep the desktop bus variables unset. The test
takes both well-known names before starting the adapter. All status,
registry and client traffic stays on the throwaway bus. The adapter opens
separate private connections for session and AT-SPI traffic.

```sh
set -eu
unset DBUS_SESSION_BUS_ADDRESS AT_SPI_BUS_ADDRESS DISPLAY WAYLAND_DISPLAY
dir=$(mktemp -d /tmp/zgpui-atspi-XXXXXXXX)
export ZGPUI_TEST_ATSPI_ADDRESS="unix:path=$dir/bus"
dbus-daemon --session --nofork --nopidfile --address="$ZGPUI_TEST_ATSPI_ADDRESS" &
pid=$!
cleanup() {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    if test -S "$dir/bus"; then unlink "$dir/bus"; fi
    rmdir "$dir"
}
trap cleanup EXIT
for attempt in $(seq 1 100); do
    if test -S "$dir/bus"; then break; fi
    sleep 0.02
done
test -S "$dir/bus"
zig test src/linux_accessibility.zig -j2 -lc --test-filter AT-SPI
```

The native test starts disabled, sends an invalidated ScreenReaderEnabled
property, answers GetAddress, sets the application Id during Embed, invokes
a button over D-Bus, disables accessibility, checks Unembed, and re-enables
with a new bus name. Without the explicit test address this case skips.
The other Linux-only test checks libdbus encoding entirely in memory.
