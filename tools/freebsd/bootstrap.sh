#!/bin/sh
# NoCloud user-data. Only nuageinit should run this on the CI seed's
# disposable guest. Keep the shutdown trap behind the environment checks.
set -eu
export PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin
set -- /dev/iso9660/[cC][iI][dD][aA][tT][aA]
[ "$(uname -s)" = FreeBSD ] && [ "$0" = /var/cache/nuageinit/user_data ] &&
    [ -e "$1" ] && [ "$(id -u)" = 0 ] || exit 1

result=1
finish() {
    trap - EXIT
    printf '\nZGPUI_FREEBSD_RESULT=%s\n' "$result" > /dev/console
    /sbin/halt -p
}
trap finish EXIT
uname -a
[ "$(uname -m)" = amd64 ]
case "$(uname -r)" in
    15.2-RELEASE*) ;;
    *) exit 1 ;;
esac
mount -t cd9660 -o ro "$1" /mnt
df -h /

# Use the release's signed package repositories. An image with pkg already
# installed doesn't need bootstrapping. Rebuild ld hints after installing.
export ASSUME_ALWAYS_YES=yes
if [ ! -x /usr/local/sbin/pkg ]; then
    /usr/sbin/pkg bootstrap -y
fi
# The signed latest channel has graphics/wgpu-native 29.0.1.1. The release
# quarterly snapshot predates that port. Keep the official trust roots.
mkdir -p /usr/local/etc/pkg/repos
cat > /usr/local/etc/pkg/repos/zgpui.conf <<'EOF'
FreeBSD-ports: {
    url: "pkg+https://pkg.FreeBSD.org/${ABI}/latest",
    mirror_type: "srv",
    signature_type: "fingerprints",
    fingerprints: "/usr/share/keys/pkg",
    enabled: yes
}
EOF
/usr/local/sbin/pkg install -y -r FreeBSD-ports pkgconf libX11 libxcb libXi libXext libXcursor \
    libXrandr libxkbcommon xkeyboard-config wayland fontconfig freetype2 \
    harfbuzz fribidi dejavu dbus libsecret libdrm xorg-vfbserver xauth \
    xdpyinfo mesa-dri vulkan-loader wgpu-native
/sbin/ldconfig -m /usr/local/lib
/usr/local/sbin/pkg query '%n-%v' pkg libX11 wayland fontconfig harfbuzz xorg-vfbserver mesa-dri vulkan-loader wgpu-native
install -d -m 1777 /tmp/.X11-unix

# Keep package setup separate from the build. No runner credentials, guest
# root privileges or external network are required to execute project code.
ifconfig vtnet0 down
pw useradd -n zgpui -m -s /bin/sh
su -l zgpui /mnt/test.sh
result=0
