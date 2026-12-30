# Darko fleet command line

`scripts/darko-fleet` lets an operator, or an AI agent, check and manage Darko on a Mac over SSH: approve or
revoke viewers on a Host, enroll or remove saved Macs on a Viewer, and read allowlisted diagnostics. It's a thin
wrapper. The work is done by the apps themselves (`Darko Host --fleet …`, `Darko Viewer --fleet …`), so the
command line uses the same keys, files and locks that the apps use.

Agents should read [`SKILL.md`](../SKILL.md) first. It's the short version of this page.

## Setup

- Install the apps in `/Applications`. You can point at other copies with `DARKO_HOST_APP` /
  `DARKO_VIEWER_APP`.
- Copy `scripts/darko-fleet` to the Mac (for example `~/bin/darko-fleet`) and make it executable.
- **Log in at the Mac's screen as the SSH user.** The Viewer is sandboxed, so `darko-fleet viewer` starts it with
  `open` inside the logged-in (Aqua) session. That session holds its keychain, its Secure Enclave key and iCloud.
  Without a console login, the Viewer verbs stop with `no_console_user` (exit 20). Recover at the Mac, or sign in
  remotely via Apple Screen Sharing (and macOS 26+ pre-boot SSH if the Mac is still at FileVault).
- **Unlock the Mac once after it starts.** The keys are kept "after first unlock", so a Mac that hasn't been unlocked
  since boot reports `device_locked_since_boot`. Darko Host cannot unlock FileVault or the Login Window on its own:
  unlock once at the Mac or via Apple Screen Sharing (after pre-boot SSH for FileVault boots), and use
  `fdesetup authrestart` for planned unattended reboots on FileVault Macs.

## Commands

```
darko-fleet host   <verb> [--json] [--dry-run] [--yes]
darko-fleet viewer <verb> [--json] [--dry-run] [--yes]
```

| Host verb | What it does |
|---|---|
| `doctor` | Checks the console user, the key (with a test signature), Screen Recording and System & App Protection Override (Accessibility on older macOS), and whether the Host is running |
| `status` | Shows the build, displays, permissions, key, approvals, the running Host, its relay and its last status line |
| `diag` | Prints diagnostics for AI (allowlisted) |
| `identity` | Prints the key (`ga1…`), its 64-hex ID and where it's stored. Never creates a key |
| `approvals list` | Lists approved viewers |
| `approvals add <key> [--name N] [--view-only]` | Approves a viewer |
| `approvals revoke <key>` | Revokes a viewer. A running Host closes its session and updates the relay |

| Viewer verb | What it does |
|---|---|
| `doctor` | Checks the console user, iCloud, the key (with a test signature), and the directory lock |
| `status` | Shows saved Macs, pins, sync state and the running Viewer. Read-only |
| `diag` | Prints diagnostics for AI (allowlisted) |
| `identity` | Prints the Viewer's key, its 64-hex ID and where it's stored. Never creates a key |
| `hosts list [--include-removed]` | Lists saved Macs |
| `hosts enroll --name N --fingerprint K --address A [--address …] [--expect-old-key OLD]` | Saves a Mac, or updates one |
| `hosts remove <key-or-name>` | Removes a saved Mac on every device and forgets its pins here |
| `hosts sync` | Sends and fetches the saved Macs now |
| `pins list` / `pins forget <host:port-or-key>` | Lists or forgets this Mac's pinned Host keys |

`<key>` is a `ga1…` key string or 64 hex digits. A typo in a `ga1` string fails its checksum. An address is
`host`, `host:port` or `[IPv6]:port`, and the port defaults to 4433.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | OK |
| 1 | Error (also: a change was saved, but iCloud didn't take all of it: `sync_incomplete`) |
| 2 | Usage: unknown verb or option, bad key or address |
| 10 | Dry run: the change was only described. Run it again with `--yes` |
| 20 | Not ready: no console user, locked since boot, no key yet, iCloud unavailable |
| 30 | Busy: the Viewer didn't hand over in 10 s (`viewer_busy`), the running Host didn't confirm in 5 s (`unconfirmed`), iCloud didn't answer in time (`sync_timed_out`), or the whole command passed its 45 s limit (`timed_out`) |
| 40 | Key mismatch (`key_mismatch`) |

`--json` prints one object, always with `exitCode` and `ok`. Failures add `error` (a stable code) and `message`.

## Safety rules

- **Every change is a dry run until you pass `--yes`.** A change without `--yes` exits 10 and describes what it
  would do. `--dry-run` never changes anything, even with `--yes`.
- **Keys are never minted or replaced.** `doctor`, `status` and `identity` only look a key up. If there's no key,
  they report `identity_missing`.
- **A key is never saved over another one.** If `hosts enroll` finds an address or a name that the saved Macs, or
  this Mac's pins, hold under a different key, it refuses with exit 40 and names the old key. If the Mac really
  got a new key (a reinstall, a new Mac at the same address), confirm that with the Mac's owner and then pass
  `--expect-old-key <old key>`. The old saved Mac is then removed and its pins move to the new key.
- **The running apps are never killed.** The Viewer hands the saved Macs over cooperatively (see below). If it
  doesn't do so in 10 s, the command line gives up with `viewer_busy` and nothing changes.
- **Ask before you change OS permissions or network settings, and make one change at a time.** The command line
  never changes either. Screen & System Audio Recording and **System & App Protection Override** on macOS 27.3+
  (**Device Control and Data Access** on macOS 27.0–27.2; **Accessibility** on older macOS — in 27.3+, Accessibility
  lists only assistive tools) are granted by the person at the Mac, in System Settings › Privacy & Security. On macOS
  27.3+, set Darko Host to **Always** rather than **Ask First** for unattended control (`AXIsProcessTrusted()` returns
  a single boolean and cannot distinguish Ask First from Always).

## Troubleshooting order

1. `darko-fleet host doctor` / `darko-fleet viewer doctor`: is the Mac ready at all?
2. `status`: what the apps are doing now, with hints.
3. `diag` on a Mac, or **Copy Diagnostics (for AI)…** on a device: the allowlisted diagnostics to paste into a
   chat. On the Mac Viewer, it's in the Help menu and in Settings › Picture. On iPhone and iPad, it's in the
   session's Connection info and in Settings.

Each hint in the output is a fixed sentence. In JSON, hints are codes such as `grant_screen_recording`.

## How it works

**Host approvals.** `approvals add|revoke` edits `approved_viewers`
(`~/Library/Application Support/Darko Display/`), holding its file lock (`approved_viewers.lock`). It then raises
`approvals.rev`. A running Host watches that folder (a change to `approved_viewers` without a new revision counts
too). It reloads the list, ends any session or handshake from a revoked key at once (the lock after a session
still applies: nobody is assumed to be at the Mac), waits up to 2 s for the relay's Worker to ack the new allowlist (the Worker ends the revoked viewer's
relayed sessions and TURN credentials before it acks), and writes `approvals.applied`. That file reports the
revision, the number of sessions closed, and `relayStatus`, which is `acked`, `relay_pending` or `off`. The
command line waits up to 5 s for it. If the Host isn't running, the change is reported as `host_not_running` and
applies at the Host's next launch. A list the Host can't read is never confirmed: it tries again every 0.5 s.

**Viewer directory.** The running Viewer holds `directory.lock` while it syncs the saved Macs. To change them,
the command line writes a `fleet-handoff` marker. The Viewer then pauses its iCloud sync (a live session and the
connect window aren't affected, and edits in Your Macs wait) and releases the lock. The command line edits a copy
it reads fresh from the file (`hosts enroll` first fetches iCloud's changes into it, and changes nothing if it
can't), sends it to iCloud, and releases the lock. Removing a Mac, or rotating its key, also deletes this Mac's
saved Auto-Unlock password for the old key. The Viewer then takes the lock back and reloads the file as the command
line left it, so it never writes its older copy back. Pins (`known_host_keys`) change under their own file lock, and
the running Viewer reloads them when the file changes.

**Status files.** While running, each app writes a status file: `host-status.json` for the Host, and
`viewer-status.json` in the Viewer's container. Each file includes the app's PID, which shows the app is really
running. The files are rewritten every 5 s while in use and removed at Quit. All fleet files are 0600, and each
is replaced whole on every write. Every change goes into `fleet-audit.log`, next to the app's other files.

**Diagnostics for AI** (`RedactedDiagnostics`) contain only flags, counts, durations, sizes, closed enums, the
build, the OS and a shortened key (`ga1qz8fw3…yhqw`). Free-form inputs are checked against a fixed format, and
anything that doesn't match is dropped. The diagnostics never contain IP addresses, host names, Mac names, full
keys, tokens, passwords, clipboard contents or log lines. `status` is for the operator and is more complete: for
example, it shows the Host's last status line.
