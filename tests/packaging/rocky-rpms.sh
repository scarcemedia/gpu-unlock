#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Check the release payload before signing it.
set -euo pipefail

shopt -s nullglob
rpms=("${1:?usage: rocky-rpms.sh RPM_DIR}"/*/*.rpm)
test "${#rpms[@]}" -eq 2
names=$(rpm -qp --qf '%{NAME}.%{ARCH}\n' "${rpms[@]}")
test "$(sort <<< "$names")" = $'gpu-unlock-dkms.noarch\ngpu-unlock-firmware.noarch'

module=("$1"/noarch/gpu-unlock-dkms-*.rpm)
firmware=("$1"/noarch/gpu-unlock-firmware-*.rpm)
version=$(rpm -qp --qf '%{VERSION}' "${module[0]}")
release=$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "${firmware[0]}")
requires=$(rpm -qp --requires "${module[0]}")
grep -Fx "gpu-unlock-firmware = $release" <<< "$requires"
grep -Fx dkms <<< "$requires"
if grep -E 'kernel[^[:space:]()]*-uname-r[[:space:]]*=|^kernel(-core|-devel)? = ' <<< "$requires"; then
    echo "The release RPM is tied to a particular kernel" >&2
    exit 1
fi

files=$(rpm -qpl "${module[0]}")
grep -Fx "/usr/src/gpu-unlock-$version/dkms.conf" <<< "$files"
grep -Fx "/usr/src/gpu-unlock-$version/main.c" <<< "$files"
if grep -E '\.ko(\.[^/]+)?$' <<< "$files"; then
    echo "The release RPM contains a precompiled module" >&2
    exit 1
fi
