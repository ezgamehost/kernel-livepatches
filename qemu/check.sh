#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Check the throttle filter's discard accounting with the qemu-io on PATH, against a
# null-co disk and a disposable file (no guest or KVM):
#   - a 4 KiB write after a 100 MiB discard through a 10 MB/s group is not delayed
#     (stock QEMU makes it wait about 10 s, the discard's length at the bps limit);
#   - forwarded discards still count as requests, even through two filters
#   - ignored discards don't queue behind the volume or instance IOPS limits
#   - ordinary I/O and explicit zero writes still pay both limits.
# Usage: qemu/check.sh
set -euo pipefail
die() { echo "FAIL: $*" >&2; exit 1; }

io() { # io <throttle-group limits> <qemu-io -c commands...>
	local limits=$1; shift
	qemu-io --object "throttle-group,id=tg0,$limits" \
		--image-opts driver=throttle,throttle-group=tg0,discard=unmap,file.driver=null-co,file.discard=unmap,file.size=10737418240 \
		"$@" >/dev/null
}
chain() { # chain <leaf discard mode> <instance IOPS> <volume IOPS> <commands...>
	# libvirt 12 puts discard=unmap on both throttle nodes. Only the
	# underlying disk knows whether TRIM will reach storage.
	local mode=$1 instance=$2 volume=$3; shift 3
	local opts=driver=throttle,throttle-group=instance,discard=unmap
	opts+=,file.driver=throttle,file.throttle-group=volume,file.discard=unmap
	opts+=,file.file.driver=null-co,file.file.discard=$mode,file.file.size=10737418240
	qemu-io --object "throttle-group,id=instance,x-iops-total=$instance" \
		--object "throttle-group,id=volume,x-iops-total=$volume,x-iops-size=262144" \
		--image-opts "$opts" "$@" >/dev/null
}
seconds() { # seconds <command...>: wall time of the command, in seconds
	local t0 t1
	t0=$(date +%s.%N)
	"$@" || return 1
	t1=$(date +%s.%N)
	echo "$t1 - $t0" | bc
}

bps=$(seconds io x-bps-total=10000000 -c "discard 0 100M" -c "write 0 4k")
echo "write after a 100 MiB discard at 10 MB/s: ${bps}s"
[ "$(echo "$bps < 1" | bc)" = 1 ] || die "the discard was charged by its length (${bps}s)"

cmds=()
for i in $(seq 0 29); do cmds+=(-c "discard $((i * 1048576)) 1M"); done
ops=$(seconds io x-iops-total=10 "${cmds[@]}")
echo "30 discards at 10 IOPS: ${ops}s"
[ "$(echo "$ops >= 1.5" | bc)" = 1 ] || die "discards no longer count against the iops limit (${ops}s)"

ignored=$(seconds chain ignore 10 10 "${cmds[@]}" -c "write 0 4k" -c "flush")
echo "30 ignored discards then a write through two 10 IOPS groups: ${ignored}s"
[ "$(echo "$ignored < 1" | bc)" = 1 ] || die "ignored discards used a group's IOPS (${ignored}s)"

for limits in "20 1000" "1000 20"; do
	read -r outer inner <<<"$limits"
	forwarded=$(seconds chain unmap "$outer" "$inner" "${cmds[@]}")
	[ "$(echo "$forwarded >= 1" | bc)" = 1 ] || die "forwarded TRIM escaped IOPS limits $limits (${forwarded}s)"
done
for op in "read" "write" "write -z"; do
	cmds=()
	for i in $(seq 0 14); do cmds+=(-c "$op $((i * 4096)) 4k"); done
	for limits in "10 1000" "1000 10"; do
		read -r outer inner <<<"$limits"
		charged=$(seconds chain ignore "$outer" "$inner" "${cmds[@]}")
		[ "$(echo "$charged >= 1" | bc)" = 1 ] || die "$op escaped IOPS limits $limits (${charged}s)"
	done
done

# Ignored TRIM leaves bytes intact. Explicit zero writes still replace them.
disk=$(mktemp)
trap 'rm -f "$disk"' EXIT
truncate -s 1M "$disk"
opts=driver=throttle,throttle-group=instance,discard=unmap
opts+=,file.driver=throttle,file.throttle-group=volume,file.discard=unmap
opts+=,file.file.driver=raw,file.file.discard=ignore
opts+=,file.file.file.driver=file,file.file.file.discard=unmap,file.file.file.filename=$disk
result=$(qemu-io --object throttle-group,id=instance,x-iops-total=1000 \
	--object throttle-group,id=volume,x-iops-total=1000 --image-opts "$opts" \
	-c "write -q -P 0x6e 0 8k" -c flush -c "discard -q 0 8k" \
	-c "read -q -P 0x6e 0 8k" -c "write -q -z 0 4k" -c flush \
	-c "read -q -P 0 0 4k" -c "read -q -P 0x6e 4k 4k") || die "TRIM or zero write failed ($result)"
[ -z "$result" ] || die "unexpected data after TRIM or zero write ($result)"
echo "OK"
