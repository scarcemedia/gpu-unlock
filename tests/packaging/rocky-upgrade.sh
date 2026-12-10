#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Run only inside a disposable Rocky 9 x86_64 guest.
set -Eeuo pipefail

old=5.14.0-687.65.1.el9_8.x86_64
new=5.14.0-741.24.1.el9_9.x86_64
fallback_image=/boot/initramfs-$old-gpu-unlock-fallback.img
check_boot=(bash "$(dirname "$0")/rocky-boot.sh")
dnf_local=(dnf -y --setopt=localpkg_gpgcheck=1 --setopt=installonly_limit=0)

transaction() {
    local output
    output=$(mktemp)
    LC_ALL=C "$@" 2>&1 | tee "$output"
    if grep -Ei 'scriptlet failed|scriptlet failure|bad exit status|dracut(\[[FE]\]|:.*(error|fail))|autoinstall.*failed|^Error:' "$output"; then
        echo "A package operation reported failure despite DNF success" >&2
        exit 1
    fi
    rm -- "$output"
}

install_kernel() {
    local version=$1
    local minor=$2
    local scratch pkg repo url status
    scratch=$(mktemp -d)
    local packages=()
    for pkg in kernel kernel-core kernel-modules-core kernel-modules kernel-devel kernel-devel-matched; do
        repo=BaseOS
        [[ $pkg != kernel-devel* ]] || repo=AppStream
        url="$repo/x86_64/os/Packages/k/$pkg-$version.rpm"
        # Exact versions may move from the live mirror into the vault.
        status=$(curl -sSL --retry 3 -w '%{http_code}' -o "$scratch/$pkg.rpm" \
            "https://dl.rockylinux.org/pub/rocky/9/$url")
        if [[ $status == 404 ]]; then
            curl -fsSL --retry 3 -o "$scratch/$pkg.rpm" \
                "https://dl.rockylinux.org/vault/rocky/$minor/$url"
        elif [[ $status != 200 ]]; then
            echo "Rocky returned HTTP $status for $url" >&2
            exit 1
        fi
        packages+=("$scratch/$pkg.rpm")
    done
    transaction "${dnf_local[@]}" install "${packages[@]}"
    rpm -q "kernel-core-$version" "kernel-devel-$version"
    rm -r -- "$scratch"
}

verify_dkms() {
    local kernel=$1
    local version=$2
    local status path
    status=$(dkms status -m gpu-unlock -v "$version" -k "$kernel")
    grep -Fx "gpu-unlock/$version, $kernel, x86_64: installed" <<< "$status"
    path=$(modinfo -k "$kernel" -F filename gpu_unlock)
    case "$path" in
        */"$kernel"/updates/dkms/gpu_unlock.ko*|*/"$kernel"/extra/gpu_unlock.ko*) ;;
        *) echo "Expected a local DKMS module for $kernel, found $path" >&2; exit 1 ;;
    esac
    [[ -f $path && ! -L $path ]]
    "${check_boot[@]}" "$kernel"
}

case "${1:?usage: rocky-upgrade.sh prepare|migrate|fallback|restore}" in
    prepare)
        # Skip Rocky's per-header hardlink deduplication in the throwaway VM.
        printf '\nHARDLINK=no\n' >> /etc/sysconfig/kernel
        printf 'dracut_rescue_image=no\n' > /etc/dracut.conf.d/99-gpu-unlock-ci.conf
        rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-Rocky-9
        dnf -y install epel-release
        install_kernel "$old" 9.8
        dnf -y --enablerepo=crb install dkms
        grubby --set-default "/boot/vmlinuz-$old"
        ;;
    migrate)
        test "$(uname -r)" = "$old"
        rpm -q "kernel-devel-$old"
        for pkg in kernel-core kernel-devel; do
            if rpm -q "$pkg-$new"; then
                echo "$pkg-$new must be absent before testing the update" >&2
                exit 1
            fi
        done
        trap 'find /var/lib/dkms \( -name make.log -o -name post_transaction.log \) -exec tail -80 {} +' ERR
        artifact=${2:?signed artifact directory required}
        key="$artifact/packaging/rpm/RPM-GPG-KEY-scarcemedia"
        rpm --import "$key" "${4:-$key}"
        rpms=("$artifact"/build/rpm/RPMS/noarch/gpu-unlock-{dkms,firmware}-*.rpm)
        legacy=${3:?legacy RPM directory required}
        transaction "${dnf_local[@]}" install "$legacy"/*.rpm
        "${check_boot[@]}" "$old"

        entry_id=$(grubby --info "/boot/vmlinuz-$old" | sed -n 's/^id="\(.*\)"$/\1/p')
        test -n "$entry_id"
        fallback_id=$entry_id-gpu-unlock-fallback
        entry_dir=/boot/loader/entries
        test ! -e "$fallback_image"
        test ! -e "$entry_dir/$fallback_id.conf"
        cp -a "/boot/initramfs-$old.img" "$fallback_image"
        sed -e "s|/initramfs-$old.img|/${fallback_image##*/}|" \
            -e 's/^title /title GPU Unlock fallback: /' \
            -e '/^options /s/$/ gpu_unlock_fallback=1/' \
            "$entry_dir/$entry_id.conf" > "$entry_dir/$fallback_id.conf"
        grep -F "initrd /${fallback_image##*/}" "$entry_dir/$fallback_id.conf"
        sha256sum "$fallback_image" > /var/tmp/gpu-unlock-fallback.sha256
        printf '%s\n' "$entry_id" > /var/tmp/gpu-unlock-old-entry

        transaction "${dnf_local[@]}" install --allowerasing "${rpms[@]}"
        if rpm -q gpu-unlock-kmod; then
            echo "Legacy kmod is still installed after the swap" >&2
            exit 1
        fi
        version=$(rpm -q --qf '%{VERSION}' gpu-unlock-dkms)
        installed=$(rpm -q gpu-unlock-dkms gpu-unlock-firmware)
        test "$installed" = "$(rpm -qp "${rpms[@]}")"
        test ! -e "/lib/modules/$old/extra/gpu-unlock/gpu_unlock.ko"
        verify_dkms "$old" "$version"

        install_kernel "$new" 9.9
        test "$(uname -r)" = "$old"
        test "$installed" = "$(rpm -q gpu-unlock-dkms gpu-unlock-firmware)"
        verify_dkms "$new" "$version"
        verify_dkms "$old" "$version"
        grubby --info "/boot/vmlinuz-$new" | grep -F "initrd=\"/boot/initramfs-$new.img\""
        sha256sum -c /var/tmp/gpu-unlock-fallback.sha256
        "${check_boot[@]}" "$old" "$fallback_image"
        grubby --info=ALL | grep -Fx "id=\"$fallback_id\""
        grub2-reboot "$fallback_id"
        ;;
    fallback)
        test "$(uname -r)" = "$old"
        grep -w 'gpu_unlock_fallback=1' /proc/cmdline
        test -d /sys/module/gpu_unlock
        sha256sum -c /var/tmp/gpu-unlock-fallback.sha256
        echo "Booted the preserved legacy entry after the DKMS swap"
        ;;
    restore)
        legacy=$(realpath "${2:?legacy RPM directory required}")
        kmod=("$legacy"/gpu-unlock-kmod-*.rpm)
        firmware=("$legacy"/gpu-unlock-firmware-*.rpm)
        transaction "${dnf_local[@]}" remove --noautoremove gpu-unlock-dkms
        transaction "${dnf_local[@]}" downgrade "${firmware[0]}"
        transaction "${dnf_local[@]}" install "${kmod[0]}"
        if rpm -q gpu-unlock-dkms; then
            echo "DKMS RPM is still installed after rollback" >&2
            exit 1
        fi
        registration=$(dkms status -m gpu-unlock)
        local_modules=$(find "/lib/modules/$new" -type f -name 'gpu_unlock.ko*')
        if [[ -n $registration || -n $local_modules ]]; then
            echo "Rollback left a DKMS registration or a local module for $new" >&2
            exit 1
        fi
        module=$(modinfo -k "$old" -n gpu_unlock)
        test "$(rpm -qf "$module" --qf '%{NAME}')" = gpu-unlock-kmod
        "${check_boot[@]}" "$old"
        listing=$(lsinitrd "/boot/initramfs-$new.img")
        if grep -q '/gpu_unlock\.ko' <<< "$listing"; then
            echo "The new initramfs still contains GPU Unlock after rollback" >&2
            exit 1
        fi
        sha256sum -c /var/tmp/gpu-unlock-fallback.sha256
        entry_id=$(cat /var/tmp/gpu-unlock-old-entry)
        grub2-set-default "$entry_id"
        grub2-editenv list | grep -Fx "saved_entry=$entry_id"
        ;;
    *) exit 2 ;;
esac
