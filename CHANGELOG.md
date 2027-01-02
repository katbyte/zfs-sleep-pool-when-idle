# Changelog

## Unreleased

- **Signed images**, each with a record of how it was built. `gh attestation verify` checks one.
- **A release needs a signed tag.** One made without `git tag -s` stops before anything is built.

## 0.1.1 (2026-12-18)

- **Shorter wake lines.** A big pool's disks are added up, and ZFS's own work is no longer named as a program.

## 0.1.0 (2026-12-16)

- **First version.** A pool's spinning disks sleep once the whole pool has been idle for `SLEEP_AFTER`.
