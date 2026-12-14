# Package-manager remove-plan fixtures

Real `apt-get -s remove`, `dnf remove --assumeno`, and
`zypper remove --dry-run` stdout captures used by
`test_fp_plan_format_fixtures` in `tests/fingerprint-install-test.sh`
to pin the transaction-plan parsers in
`fingerprint/install-fingerprint.sh` against observed manager output
(instead of imagined text).

## Provenance

Captured from Cross-Distro Integration & Docs QA run 49208071475
(`gh run view --log` per job, timestamps and log-line prefixes
stripped; plan text otherwise byte-verbatim):

- Ubuntu 24.04 apt leg: job 151381059692.
- Fedora 42 dnf leg: job 151381059570.
- openSUSE Leap 16.0 zypper leg: job 151381059801.

The CI witness packages are the distro stock names
(`libfprint-2-2` on apt/zypper, `libfprint` on dnf), while the
production parsers hardcode the project target `libfprint-crfpmoc`.
Each fixture therefore renames only the witness package token(s) to
`libfprint-crfpmoc`; every other byte is the captured text or a
documented minimal edit below.

| File | Source | Adaptations | Expected parse |
| --- | --- | --- | --- |
| `apt-collateral.txt` | Job 151381059692, simulate output lines | Witness rename only. Keeps the `2 to remove and 31 not upgraded` summary and the autoremove advisory block. | Reject, extra `fprintd` |
| `apt-clean.txt` | Same capture as above | Drop the `fprintd` header token and its `Remv` line; summary `2 to remove` becomes `1 to remove` (the real `31 not upgraded` count and advisory block are kept). | Accept |
| `dnf-collateral.txt` | Job 151381059570, `--assumeno` output lines | First-token rename (`libfprint` to `libfprint-crfpmoc`) on the target line only. Keeps the real `Removing:           8 packages` spacing. | Reject, extras named (incl. `fprintd`) |
| `dnf-clean.txt` | Same capture as above | Drop the dependent/unused-dependency sections (header plus target line only); summary `8 packages` becomes `1 packages` keeping the real spacing. | Accept |
| `zypper-clean.txt` | Job 151381059801, `--dry-run` output incl. trailer | Witness rename only. Keeps the real `is going to be REMOVED:` header and size-change trailer. | Accept |
| `zypper-collateral.txt` | Derived from `zypper-clean.txt` | Plural `are going to be REMOVED:` header, added `fprintd` name line, trailer `2 packages to remove.` | Reject, extra `fprintd` |

## Licensing note

These capture files intentionally carry no in-file SPDX lines: any
added header line would become parser input and change the very
grammar under test. They are instead covered by the
`tests/fixtures/plan-formats/*.txt` annotation in `REUSE.toml`
(CC0-1.0, factual manager output captured from CI logs).
