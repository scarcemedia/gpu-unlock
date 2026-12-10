#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Verify an existing image; never rebuild it here to make a failing check pass.
set -euo pipefail

kernel=${1:?usage: rocky-boot.sh KERNEL [INITRAMFS]}
image=${2:-/boot/initramfs-$kernel.img}
trap 'echo "GPU Unlock verification failed: $kernel ($image), line $LINENO" >&2' ERR

listing=$(lsinitrd "$image")
# Use the module embedded in this image, which may differ from the on-disk
# module after an RPM swap. Check its vermagic and its own firmware list.
image_module=$(awk -v k="$kernel" '$NF ~ /\/gpu_unlock\.ko(\.[^/]+)?$/ && index($NF, "lib/modules/" k "/") {print $NF}' <<< "$listing")
test -n "$image_module"
if [[ $# == 1 ]]; then
    module=$(modinfo -k "$kernel" -F filename gpu_unlock)
    vermagic=$(modinfo -F vermagic "$module")
    test "${vermagic%% *}" = "$kernel"
    echo "$module: $vermagic"
    disk_module=${module#/}
    test "${image_module#usr/}" = "${disk_module#usr/}"
fi
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
extracted="$scratch/${image_module##*/}"
lsinitrd -f "$image_module" "$image" > "$extracted"
vermagic=$(modinfo -F vermagic "$extracted")
test "${vermagic%% *}" = "$kernel"
firmware=$(modinfo -F firmware "$extracted")
test -n "$firmware"
while IFS= read -r asset; do
    awk -v asset="$asset" '
        { path=$NF; sub(/^usr\//, "", path); sub(/\.(xz|zst|gz)$/, "", path) }
        path == "lib/firmware/" asset { found=1 }
        END { exit !found }
    ' <<< "$listing" || { echo "$image is missing $asset" >&2; exit 1; }
done <<< "$firmware"
force_drivers=$(lsinitrd -f /etc/cmdline.d/20-force_drivers.conf "$image")
grep -Fx 'rd.driver.pre=gpu_unlock' <<< "$force_drivers"
echo "$image: matching gpu_unlock module and all declared firmware"
