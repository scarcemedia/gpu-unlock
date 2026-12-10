#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail

artifact=$(realpath "${1:?usage: rocky-vm.sh SIGNED_ARTIFACT_DIR}")
tests=$(realpath tests/packaging)
work=$(mktemp -d)
cd "$work"
cleanup() {
    if [[ -f qemu.pid ]]; then kill "$(cat qemu.pid)" || :; fi
    rm -r -- "$work"
}
trap cleanup EXIT
trap 'if [[ -f serial.log ]]; then tail -100 serial.log >&2; fi' ERR

image=Rocky-9-GenericCloud-Base-9.8-20260525.0.x86_64.qcow2
curl -fsSLO --retry 3 "https://dl.rockylinux.org/vault/rocky/9.8/images/x86_64/$image"
sha256sum -c <<< "92c206cc6f790c61583247eefe87890f8828420662c17cacf247cec78ab4eec8  $image"
qemu-img create -q -f qcow2 -F qcow2 -b "$image" rocky.qcow2 16G
ssh-keygen -q -t ed25519 -N '' -f guest-key
printf '#cloud-config\nssh_authorized_keys:\n  - %s\n' "$(cat guest-key.pub)" > user-data
printf 'instance-id: gpu-unlock-ci\nlocal-hostname: gpu-unlock-ci\n' > meta-data
xorriso -as mkisofs -quiet -output seed.img -volid cidata -joliet -rock user-data meta-data

mkdir legacy
for package in x86_64/gpu-unlock-kmod-2.0.0-1.scarcemedia.6.el9.x86_64.rpm \
               noarch/gpu-unlock-firmware-2.0.0-1.scarcemedia.6.el9.noarch.rpm; do
    curl -fsSL --retry 3 -o "legacy/${package##*/}" \
        "https://nexus.custenborder.com/repository/gpu-unlock/$package"
done

accel=(-accel 'tcg,thread=multi' -cpu max)
if [[ -r /dev/kvm && -w /dev/kvm ]]; then accel=(-accel kvm -cpu host); fi
port=22222
/usr/libexec/qemu-kvm "${accel[@]}" -smp 4 -m 4096 -display none -serial file:serial.log \
    -daemonize -pidfile qemu.pid \
    -drive file=rocky.qcow2,format=qcow2,if=virtio \
    -drive file=seed.img,format=raw,if=virtio,readonly=on \
    -netdev "user,id=net,hostfwd=tcp:127.0.0.1:$port-:22" -device virtio-net-pci,netdev=net
options=(-i "$work/guest-key" -o BatchMode=yes -o ConnectTimeout=3 \
    -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$work/known_hosts")
guest=rocky@127.0.0.1
ssh_guest=(ssh "${options[@]}" -p "$port" "$guest")

wait_for_boot() {
    local previous_id=${1:-}
    local current_id
    for ((attempt=0; attempt<120; attempt++)); do
        if current_id=$("${ssh_guest[@]}" cat /proc/sys/kernel/random/boot_id 2>/dev/null) &&
           [[ -n $current_id && $current_id != "$previous_id" ]]; then
            return
        fi
        sleep 5
    done
    echo 'Rocky guest did not boot' >&2
    return 1
}
reboot_guest() {
    local previous_id
    previous_id=$("${ssh_guest[@]}" cat /proc/sys/kernel/random/boot_id)
    "${ssh_guest[@]}" sudo systemd-run --on-active=2s systemctl reboot
    wait_for_boot "$previous_id"
    "${ssh_guest[@]}" sudo cloud-init status --wait
}

wait_for_boot
"${ssh_guest[@]}" sudo cloud-init status --wait
scp -r "${options[@]}" -P "$port" "$artifact" legacy "$tests" "$guest:"
"${ssh_guest[@]}" sudo bash packaging/rocky-upgrade.sh prepare
reboot_guest
"${ssh_guest[@]}" sudo bash packaging/rocky-upgrade.sh migrate "${artifact##*/}" legacy
reboot_guest
"${ssh_guest[@]}" sudo bash packaging/rocky-upgrade.sh fallback
"${ssh_guest[@]}" sudo bash packaging/rocky-upgrade.sh restore legacy
