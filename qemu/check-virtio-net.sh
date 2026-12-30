#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Run upstream's x86 virtio-net qtests in the build container before signing.
# The packaged QEMU omits the qtest accelerator. Use the build's own modules
# and a copy of its executable outside qemu-bundle so it finds distro firmware.
# Usage: qemu/check-virtio-net.sh /build/qemu/b/qemu
set -euo pipefail
build=$(realpath "${1:?missing QEMU build directory}")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export QEMU_MODULE_DIR="$build" QTEST_QEMU_BINARY="$tmp/qemu-system-x86_64"
cp "$build/qemu-system-x86_64" "$QTEST_QEMU_BINARY"

nic=/x86_64/pc/i440FX-pcihost/pci-bus-pc/pci-bus/virtio-net-pci
for test in virtio-net/virtio-net-tests/{basic,rx_stop_cont,announce-self,vhost-user/{multiqueue,migrate,reconnect}} \
	virtio-net-pci-tests/hotplug; do
	timeout 60 "$build/tests/qtest/qos-test" -p "$nic/$test" | tee "$tmp/test.log"
	# GLib can exit successfully when no test matched the filter, or on skip.
	grep -Fxq "ok 1 $nic/$test" "$tmp/test.log" || { echo "missing or skipped: $test" >&2; exit 1; }
done
