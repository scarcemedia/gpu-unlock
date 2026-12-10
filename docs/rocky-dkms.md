# Rocky Linux 9 GPU Unlock RPMs

Install the signed `gpu-unlock-dkms` and `gpu-unlock-firmware` RPMs at the
same pinned version and release. `gpu-unlock-dkms` supplies the source,
and DKMS builds `gpu_unlock` locally for each kernel with matching
`kernel-devel`. Keep the two GPU Unlock RPMs pinned across kernel updates.
Install the new `kernel` and exact `kernel-devel` together in one DNF
transaction so the DKMS kernel-install hook can build before dracut runs.
Keep the previous kernel and its headers until the canary has succeeded.
For routine `dnf upgrade` runs, use your existing package pinning or
`dnf versionlock add gpu-unlock-dkms gpu-unlock-firmware` after installing
the desired pair (`python3-dnf-plugin-versionlock` provides the command).

The **Rocky RPMs** workflow signs once, then uses that artifact in a
disposable Rocky guest. It starts on `5.14.0-687.65.1.el9_8.x86_64`,
migrates from the signed legacy RPMs, installs
`5.14.0-741.24.1.el9_9.x86_64` and its headers while the old kernel is
still running, checks both initramfs images, boots the preserved legacy
entry, and reinstalls the signed legacy packages. It checks the live
Rocky repository and then the vault for exact versions; an unavailable
package fails verification visibly.
Publishing takes the same signed artifact and requires both passing
verification and the workflow's explicit `publish` option.

## Canary: migrate from `gpu-unlock-kmod`

Run as root on the canary. The examples assume standard Rocky 9 GRUB/BLS
entries in `/boot/loader/entries` and Secure Boot disabled. RPM signatures
authenticate the packages; they are separate from kernel module signing.
Use the trusted repository signing key, save both currently installed
legacy RPMs locally, and stage the exact new pair (`$dkms_rpm` and
`$firmware_rpm`). Check that `kernel-devel-$old` and `kernel-devel-$target`
are installed for both installed kernels before the swap. `dkms` is
available from EPEL (with Rocky CRB enabled for dependencies).

Before changing any packages, copy the initramfs from a **known-working**
entry. The legacy package's erase script regenerates the standard old
initramfs, so leaving the old entry alone does not preserve the original
image. This example is for the single standard initramfs line; preserve
any separate microcode lines and review the copied BLS entry. Check that
`/boot` has room for the extra image and for dracut to build replacement
images. Keep both saved RPMs off `/boot`.

```bash
set -euo pipefail
old=5.14.0-687.65.1.el9_8.x86_64
target=5.14.0-741.24.1.el9_9.x86_64
rpm -q "kernel-core-$old" "kernel-devel-$old" "kernel-core-$target" "kernel-devel-$target"
grubby --info "/boot/vmlinuz-$old"
entry_id=$(grubby --info "/boot/vmlinuz-$old" | sed -n 's/^id="\(.*\)"$/\1/p')
test -n "$entry_id"
fallback_id=$entry_id-gpu-unlock-fallback
entries=/boot/loader/entries
fallback_image=/boot/initramfs-$old-gpu-unlock-fallback.img
test ! -e "$fallback_image"
test ! -e "$entries/$fallback_id.conf"
cp -a "/boot/initramfs-$old.img" "$fallback_image"
sed -e "s|/initramfs-$old.img|/${fallback_image##*/}|" \
    -e 's/^title /title GPU Unlock fallback: /' \
    "$entries/$entry_id.conf" > "$entries/$fallback_id.conf"
grep -F "initrd /${fallback_image##*/}" "$entries/$fallback_id.conf"
sha256sum "$fallback_image" > /root/gpu-unlock-fallback.sha256
bash tests/packaging/rocky-boot.sh "$old" "$fallback_image"
```

Import the trusted key and verify that **both** staged RPMs report
`digests signatures OK`. Use one DNF transaction so the conflict removes
the legacy kmod and the firmware advances with the DKMS package. Review
the transaction before accepting; the only expected erase is
`gpu-unlock-kmod`.

```bash
rpm -q "kernel-devel-$old" "kernel-devel-$target"
test -d "/lib/modules/$old/build"
test -d "/lib/modules/$target/build"
rpm --import packaging/rpm/RPM-GPG-KEY-scarcemedia
rpm --checksig "$dkms_rpm" "$firmware_rpm"
dnf --setopt=localpkg_gpgcheck=1 install --allowerasing "$dkms_rpm" "$firmware_rpm"
```

### Pre-reboot checks

An RPM scriptlet can fail even if DNF exits successfully. Gate the canary
on these checks, including the image DNF will actually boot. If a build or
image check fails, stop and inspect the transaction output,
`/var/lib/dkms/gpu-unlock/`, and dracut output before rebooting.

```bash
rpm -q gpu-unlock-dkms gpu-unlock-firmware
if rpm -q gpu-unlock-kmod; then exit 1; fi
version=$(rpm -q --qf '%{VERSION}' gpu-unlock-dkms)
for k in "$old" "$target"; do
    dkms status -m gpu-unlock -v "$version" -k "$k" |
        grep -Fx "gpu-unlock/$version, $k, x86_64: installed"
    modinfo -k "$k" -n gpu_unlock
    bash tests/packaging/rocky-boot.sh "$k"
    modinfo -k "$k" -F vermagic nvidia
done
sha256sum -c /root/gpu-unlock-fallback.sha256
bash tests/packaging/rocky-boot.sh "$old" "$fallback_image"
grubby --info=ALL | grep -Fx "id=\"$fallback_id\""
grubby --info "/boot/vmlinuz-$target"
grubby --default-kernel
```

Confirm the `gpu_unlock` paths are under each kernel's own `updates/dkms`
(or DKMS `extra`) directory, the NVIDIA vermagic starts with its target
kernel release, and the intended BLS entry retains the node's
`gpu_unlock.targets=` argument and points at the checked image. The helper
checks the module and its vermagic inside the image, all firmware it
declares, and the early-load instruction. If the known-good image also
carries NVIDIA, verify its NVIDIA modules are still present in the
fallback copy. Keep console access for rollback.

### Rollback

At the GRUB menu select **GPU Unlock fallback:** for the old kernel, or use
`grub2-reboot "$fallback_id"` for a one-time boot. Leave the old kernel
installed. To make the package rollback durable, remove DKMS, downgrade
firmware, and reinstall the saved signed legacy kmod. Keep the verified
fallback entry throughout; do not reboot between these transactions.
If you applied DNF version locks, remove the two GPU Unlock locks first.

```bash
dnf remove --noautoremove gpu-unlock-dkms
dnf --setopt=localpkg_gpgcheck=1 downgrade "$legacy_firmware_rpm"
dnf --setopt=localpkg_gpgcheck=1 install "$legacy_kmod_rpm"
test "$(rpm -qf "$(modinfo -k "$old" -n gpu_unlock)" --qf '%{NAME}')" = gpu-unlock-kmod
bash tests/packaging/rocky-boot.sh "$old"
grub2-set-default "$entry_id"
grub2-editenv list | grep -Fx "saved_entry=$entry_id"
```

Keep the copied BLS entry and its image until rollback or the canary is
confirmed. Do not boot the newer kernel with the legacy kmod restored.
