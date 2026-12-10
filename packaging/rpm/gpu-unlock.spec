%global nvidia_version 610.43.03
%global debug_package %{nil}
# GPU firmware ELF files must not be modified by the host strip tool.
%global __strip /bin/true

# Rocky's kernel installer can create weak links despite DKMS opting out.
# Remove them before DKMS removal makes dracut follow a dangling link.
%define prune_weak_links() \
for weak in /lib/modules/*/weak-updates; do \
    [ -d "$weak" ] || continue \
    if links=$(find "$weak" -type l -name 'gpu_unlock.ko*' -delete -print); then \
        k=${weak%/weak-updates}; k=${k##*/} \
        if [ -n "$links" ]; then depmod -a "$k" || failed=1; fi \
    else \
        failed=1 \
    fi \
done

Name: gpu-unlock
Version: 2.0.0
Release: 1%{?dist}
Summary: RTX 3090 BF16 unlock before the NVIDIA driver loads
License: GPL-2.0-only
ExclusiveArch: x86_64
BuildArch: noarch
Source0: gpu-unlock-%{version}.tar.xz
Source1: https://download.nvidia.com/XFree86/NVIDIA-kernel-module-source/NVIDIA-kernel-module-source-%{nvidia_version}.tar.xz
Source2: https://download.nvidia.com/XFree86/Linux-x86_64/%{nvidia_version}/NVIDIA-Linux-x86_64-%{nvidia_version}-no-compat32.run
# NVIDIA inputs stay out of the source RPM (it becomes a .nosrc.rpm).
NoSource: 1
NoSource: 2
BuildRequires: make
BuildRequires: gcc
BuildRequires: python3
BuildRequires: zstd

%description
Kernel module that unlocks RTX 3090 BF16 throughput before the unmodified
NVIDIA driver binds, opted in on the kernel command line.

%package dkms
Summary: GPU Unlock kernel module source for DKMS
Requires: dkms, dracut, kmod
Requires: gpu-unlock-firmware = %{version}-%{release}
Requires(post): dkms
Requires(preun): dkms, findutils, kmod
Requires(posttrans): dkms, dracut, findutils, kmod
Requires(postun): dracut, findutils, kmod
Conflicts: gpu-unlock-kmod

%description dkms
DKMS source for gpu_unlock, built locally for each kernel and loaded ahead
of nvidia. It does nothing unless gpu_unlock.targets= is on the kernel
command line.

%package firmware
Summary: Locally generated pinned NVIDIA firmware for GPU unlock
License: LicenseRef-NVIDIA AND GPL-2.0-only

%description firmware
Firmware assets generated locally from verified upstream inputs.

%prep
sha256sum -c - <<EOF
7e118923c7a23edc36114d63273a46e3e04e9af98695a42203e7ac2dfe9fc1dc  %{SOURCE1}
e084451db730a6df29d3d74f655749c4d236e3c945f7d94b5205e84318fe2f90  %{SOURCE2}
EOF
%autosetup
test "$(cat VERSION)" = "%{version}"

%build
%make_build INPUTS=%{_sourcedir} ASSETS="$PWD/assets" firmware

%install
make DESTDIR=%{buildroot} ASSETS="$PWD/assets" \
    install-dkms install-firmware install-dracut

%files dkms
%license licenses/GPL-2.0.txt licenses/CMP40HX-MIT.txt licenses/NVIDIA-MIT.txt
%doc %{_docdir}/gpu-unlock
%{_usrsrc}/gpu-unlock-%{version}
%{_prefix}/lib/dracut/dracut.conf.d/gpu-unlock.conf

%files firmware
%license %{_defaultlicensedir}/gpu-unlock-firmware
%{_prefix}/lib/firmware/gpu-unlock

%post dkms
set -e
# DKMS creates the upgrade lock even when this version is already registered.
dkms add -m gpu-unlock -v %{version} --rpm_safe_upgrade || [ "$?" -eq 3 ]

%preun dkms
set -e
failed=0
%prune_weak_links
[ "$failed" -eq 0 ]
if [ -d /var/lib/dkms/gpu-unlock/%{version} ]; then
    dkms remove -m gpu-unlock -v %{version} --all --rpm_safe_upgrade
fi

%posttrans dkms
# Run after any conflicting kmod has been removed, including on the pending
# boot kernel. Later kernels are handled by DKMS's kernel-install hook.
failed=0
%prune_weak_links
for build in /lib/modules/*/build; do
    [ -d "$build" ] || continue
    k=${build%/build}; k=${k##*/}
    if ! dkms build -m gpu-unlock -v %{version} -k "$k" --force ||
       ! dkms install -m gpu-unlock -v %{version} -k "$k" --force ||
       ! dracut --force --kver "$k"; then
        echo "gpu-unlock: DKMS build/install or initramfs failed for $k" >&2
        failed=1
    fi
done
exit "$failed"

%postun dkms
if [ "$1" -eq 0 ]; then
    failed=0
    %prune_weak_links
    for modules in /lib/modules/*/; do
        k=${modules%/}; k=${k##*/}
        image=/boot/initramfs-$k.img
        [ -f "$image" ] || continue
        if ! listing=$(lsinitrd "$image"); then
            failed=1
        elif grep -q '/gpu_unlock\.ko' <<EOF
$listing
EOF
        then
            dracut --force --kver "$k" || failed=1
        fi
    done
    exit "$failed"
fi

%changelog
* Tue Oct 27 2026 Zagitta <zetlon+github@gmail.com> - 2.0.0-1
- Add Turing and Ada Lovelace support.

* Mon Sep 28 2026 Zagitta <zetlon+github@gmail.com> - 1.1.0-1
- Initial release.
