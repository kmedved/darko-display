---
name: darko-fleet
description: Check, troubleshoot and manage Darko Host and Darko Viewer on a Mac over SSH with scripts/darko-fleet
  (approve or revoke viewers, enroll or remove saved Macs, allowlisted diagnostics). Use when asked to diagnose a
  Darko connection, approve a device, or add a Mac to a Viewer.
---

# Darko fleet

`darko-fleet host <verb>` drives Darko Host, and `darko-fleet viewer <verb>` drives Darko Viewer, on the Mac
you're SSH'd into. Add `--json` for machine-readable output: it's one object, always with `exitCode`. The full
runbook is [docs/FLEET.md](docs/FLEET.md).

## Before anything

- The SSH user must be **logged in at the Mac's screen**, and the Mac must have been **unlocked once since it
  started**. Otherwise you get `no_console_user` or `device_locked_since_boot` (exit 20). Darko Host cannot unlock
  FileVault or the Login Window on its own: recover at the Mac, or remotely via Apple's native pre-boot SSH (macOS 26+
  FileVault unlock) and Apple Screen Sharing (Login Window / first unlock). For planned unattended reboots on FileVault
  Macs, use `fdesetup authrestart`.

## Troubleshoot in this order

1. `darko-fleet host doctor` and `darko-fleet viewer doctor`
2. `darko-fleet host status` and `darko-fleet viewer status`. Follow the `hints`.
3. `darko-fleet host diag` and `darko-fleet viewer diag`. On a phone or iPad, ask the user for **Copy Diagnostics
   (for AI)…** (in the session's Connection info, or in Settings).

## Verbs

- Host: `doctor`, `status`, `diag`, `identity`, `approvals list`, `approvals add <key> [--name N] [--view-only]`,
  `approvals revoke <key>`
- Viewer: `doctor`, `status`, `diag`, `identity`, `hosts list [--include-removed]`,
  `hosts enroll --name N --fingerprint K --address host[:port] [--address …] [--expect-old-key OLD]`,
  `hosts remove <key-or-name>`, `hosts sync`, `pins list`, `pins forget <host:port-or-key>`

Keys are `ga1…` strings or 64 hex digits. Get a Host's key with `darko-fleet host identity` on that Host.

## Rules

- **Dry run first.** Run a change without `--yes`, read the plan (exit 10), and add `--yes` only once the plan is
  what the user asked for.
- **Never pass `--expect-old-key` on your own.** Exit 40 (`key_mismatch`) means a different key is already saved
  for that Mac. That's either a reinstalled Mac or an impostor. Ask the user to confirm the key change first.
- **One change at a time.** After each change, check the result before making the next one.
- **Ask before changing OS permissions or network settings.** Screen & System Audio Recording and **System & App
  Protection Override** on macOS 27.3+ (**Device Control and Data Access** on macOS 27.0–27.2; **Accessibility** on
  older macOS — in 27.3+, Accessibility lists only assistive tools) in System Settings › Privacy & Security are granted
  by the person at the Mac. On macOS 27.3+, choose **Always** rather than **Ask First** for unattended control
  (`AXIsProcessTrusted()` returns a single boolean and cannot distinguish Ask First from Always).
- **Never force-quit or kill Darko Host or Darko Viewer.** On `viewer_busy` or `unconfirmed` (exit 30), wait and
  retry. On `timed_out` or `sync_timed_out` (also 30), check `status` / `hosts list` before retrying a change.

## Exit codes

0 ok · 1 error (`sync_incomplete`: saved, but iCloud didn't take all of it yet) · 2 usage · 10 needs `--yes` ·
20 not ready · 30 busy or unconfirmed · 40 key mismatch
