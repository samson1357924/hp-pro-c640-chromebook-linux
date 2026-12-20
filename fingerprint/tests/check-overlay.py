#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
# SPDX-FileCopyrightText: 2026 HP Pro c640 Linux Enablement Contributors
"""Validate the release overlay without extracting untrusted paths."""
import hashlib
import pathlib
import re
import tarfile

root = pathlib.Path(__file__).resolve().parents[2]
driver = root / 'fingerprint/driver'
archive = root / 'fingerprint/packaging/crfpmoc-driver-overlay.tar.gz'
prefix = 'libfprint/drivers/crfpmoc/'
expected = {prefix + p.name: p.read_bytes() for p in driver.iterdir() if p.is_file()}
dirs = {'libfprint', 'libfprint/drivers', 'libfprint/drivers/crfpmoc'}
with tarfile.open(archive, 'r:gz') as tar:
    seen = set()
    for member in tar:
        name = member.name.rstrip('/')
        if name in seen:
            raise SystemExit(f'duplicate archive member: {name}')
        seen.add(name)
        if member.isdir() and name in dirs:
            continue
        if not member.isfile() or name not in expected:
            raise SystemExit(f'unexpected archive member: {name}')
        if tar.extractfile(member).read() != expected[name]:
            raise SystemExit(f'overlay differs: {name}')
    if seen != set(expected) | dirs:
        raise SystemExit(f'archive members differ: {(set(expected) | dirs) ^ seen}')
pkg = (archive.parent / 'PKGBUILD').read_text()
match = re.search(r"sha256sums=\(\s*['\"]SKIP['\"]\s*['\"]([0-9a-f]{64})['\"]", pkg)
if not match or match.group(1) != hashlib.sha256(archive.read_bytes()).hexdigest():
    raise SystemExit('PKGBUILD overlay checksum mismatch')
print('Overlay members, contents and PKGBUILD checksum verified')
