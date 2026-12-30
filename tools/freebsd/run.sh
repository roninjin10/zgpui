#!/usr/bin/env bash
# Run only on a disposable x86-64 Linux CI worker. Nothing is mounted from
# the host into the VM. The only inputs are the release image and seed ISO.
set -euo pipefail
cd "$(dirname "$0")/../.."
[[ $(uname -s) == Linux && $(uname -m) == x86_64 && $EUID != 0 && -r /dev/kvm && -w /dev/kvm ]] || {
    echo 'Expected an unprivileged x86-64 Linux worker with KVM access' >&2
    exit 1
}
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -m 755 "$tmp/seed"

download() {
    local url="$1" digest="$2" destination="$3"
    curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 \
        --connect-timeout 20 --max-time 300 "$url" -o "$destination"
    printf '%s  %s\n' "$digest" "$destination" | sha256sum -c -
}

# FreeBSD's release-specific amd64/Latest/CHECKSUM.SHA256 and the shasum
# under 0.17.1 / x86_64-freebsd in https://ziglang.org/download/index.json.
download https://download.freebsd.org/releases/VM-IMAGES/15.2-RELEASE/amd64/Latest/FreeBSD-15.2-RELEASE-amd64-BASIC-CLOUDINIT-ufs.qcow2.xz \
    e07479cac65f61f44623b3251aeae53223887e0fc2347d84ed190f01e9d1425b "$tmp/guest.qcow2.xz"
download https://ziglang.org/download/0.17.1/zig-x86_64-freebsd-0.17.1.tar.xz \
    fd8b9728f05db2a9942fc1f18087c0e0d6dfccb7a51557b06cf026d3e4c78542 "$tmp/seed/zig.tar.xz"

# The image's growfs service expands UFS on first boot. The extra capacity
# is sparse. Build caches are private to the guest and disappear on exit.
xz -d "$tmp/guest.qcow2.xz"
qemu-img resize -f qcow2 "$tmp/guest.qcow2" 14G

# nuageinit reads NoCloud metadata and runs user-data after networking.
# Supply the exact revision under test, excluding .git and runner state.
git archive --format=tar HEAD > "$tmp/seed/source.tar"
printf 'instance-id: zgpui-ci\nlocal-hostname: zgpui-ci\n' > "$tmp/seed/meta-data"
cp tools/freebsd/bootstrap.sh "$tmp/seed/user-data"
cp tools/freebsd/test.sh "$tmp/seed/test.sh"
chmod 644 "$tmp/seed/"*
genisoimage -quiet -R -V CIDATA -o "$tmp/seed.iso" "$tmp/seed"

# Do not interpret guest output as workflow commands. There is no SSH
# server exposed on the host, guest file sync or long-lived VM state.
token="$(cat /proc/sys/kernel/random/uuid)"
printf '::stop-commands::%s\n' "$token"
status=0
timeout --kill-after=30s 35m qemu-system-x86_64 \
    -accel kvm -cpu host -smp 2 -m 8192 \
    -display none -monitor none -serial stdio -no-reboot \
    -drive "file=$tmp/guest.qcow2,format=qcow2,if=virtio" \
    -drive "file=$tmp/seed.iso,format=raw,media=cdrom,readonly=on" \
    -nic user,model=virtio-net-pci,ipv6=off \
    -sandbox on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny \
    </dev/null 2>&1 | tee "$tmp/serial.log" || status=$?
printf '\n::%s::\n' "$token"

# QEMU also exits zero on a clean shutdown following a guest build error.
# Reject missing, duplicate or nonzero results, and timeouts or VM errors.
result="$(tr -d '\r' < "$tmp/serial.log" | grep -a '^ZGPUI_FREEBSD_RESULT=' || true)"
if [[ $status != 0 || $result != ZGPUI_FREEBSD_RESULT=0 ]]; then
    echo "::error::QEMU status $status. FreeBSD did not report one successful test run."
    exit 1
fi
echo 'FreeBSD native headless, unit and X11 Vulkan tests passed.'
