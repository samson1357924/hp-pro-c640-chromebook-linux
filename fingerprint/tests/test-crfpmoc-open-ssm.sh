#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# SPDX-FileCopyrightText: 2026 HP Pro c640 Linux Enablement Contributors
# Link the pinned upstream objects with wrapped ioctls and emulation check.
# The fake device path is /dev/null; no fingerprint keys are read.
set -euo pipefail
unset CDPATH
build=${1:?usage: test-crfpmoc-open-ssm.sh UPSTREAM_BUILD}
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
src=$(cd -- "$build/.." && pwd)
build=$(cd -- "$build" && pwd)
read -r -a cflags <<< "$(pkg-config --cflags gio-2.0 gusb gudev-1.0)"
read -r -a libs <<< "$(pkg-config --libs gio-2.0 gmodule-2.0 gusb gudev-1.0 json-glib-1.0 pixman-1 openssl)"
sanitizer_flags=()
if [[ ${SANITIZER:-none} == address,undefined ]]; then
    sanitizer_flags=("-fsanitize=address,undefined" -fno-omit-frame-pointer)
elif [[ ${SANITIZER:-none} != none ]]; then
    echo "Unsupported sanitizer: $SANITIZER" >&2
    exit 1
fi
"${CC:-cc}" "${sanitizer_flags[@]}" -o "$tmp/test" "$root/fingerprint/tests/test-crfpmoc-open-ssm.c" \
    -I"$src/libfprint" -I"$build" -I"$build/libfprint" -I"$root/fingerprint/driver" \
    "${cflags[@]}" "$build"/libfprint/libfprint-2.so.2.0.0.p/*.o \
    -Wl,--start-group "$build/libfprint/libfprint-drivers.a" "$build/libfprint/libfprint-private.a" "$build/libfprint/libnbis.a" -Wl,--end-group \
    -Wl,--wrap=ioctl -Wl,--wrap=fpi_device_emulation_mode_enabled -Wl,--wrap=fpi_ssm_next_state \
    "${libs[@]}" -lm -pthread
"$tmp/test"
