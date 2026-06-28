# Remove-VMwareTools-Proxmox

**Version 1.0.1**

A PowerShell script that **safely** removes leftover VMware Tools components from a
Windows guest after it has been migrated (V2V) from **VMware ESXi** to **Proxmox VE**.

Built and tested on **Windows Server 2025**, and works on Server 2016–2022 / Windows 10–11.

---

## Why this exists

After you migrate a VM from ESXi to Proxmox, VMware Tools no longer works, but it
does **not** cleanly uninstall itself. What stays behind:

- VMware services (`VMTools`, `VGAuthService`, `GISvc`, …)
- Boot‑start **filter drivers** (`vmci`, `vsock`, `vsepflt`, `vnetflt`, …) that log
  *"driver failed to load"* errors on every boot
- Storage / network / video drivers (`pvscsi`, `vmxnet3`, `vm3dmp`, …)
- Registry entries (Installer products/features, Uninstall keys, `HKLM\SOFTWARE\VMware, Inc.`)
- **Ghost (non‑present) devices** cluttering Device Manager
- ~500 MB of files in `C:\Program Files\VMware` and `C:\Program Files\Common Files\VMware`

This script removes all of it and prints a full report of what it did.

> It is inspired by [broestls' gist](https://gist.github.com/broestls/f872872a00acee2fca02017160840624),
> rewritten with a critical safety guard, modern‑OS / driver / ghost‑device cleanup,
> robust error handling, and reporting.

---

## The key safety feature

**It never removes a driver that is currently in use.**

Before doing anything, the script enumerates every driver bound to a **present**
device and puts it on a protected list. So it can never pull the storage or network
driver out from under a running OS — no `INACCESSIBLE_BOOT_DEVICE`, no dead NIC.

In practice this means:

- If the disk still boots on VMware PVSCSI, `pvscsi` is **kept**.
- Once you switch the Proxmox disk to VirtIO‑SCSI / SATA and reboot, `pvscsi` is no
  longer in use and a re‑run removes it cleanly.

The script is therefore **safe to run at any point** during the migration — it only
removes what is genuinely orphaned.

---

## Requirements

- Windows PowerShell **5.1** (built into Windows) or PowerShell 7+
- **Administrator** privileges (the script declares `#Requires -RunAsAdministrator`)
- Run it **inside the migrated Windows guest**, not on the Proxmox host

---

## Usage

### Option A — for technical users (PowerShell)

```powershell
# Preview only — shows what WOULD be removed, changes nothing
.\Remove-VMwareTools-Proxmox.ps1 -DryRun

# Interactive run (asks for confirmation, shows the plan first)
.\Remove-VMwareTools-Proxmox.ps1

# Unattended run (no prompt)
.\Remove-VMwareTools-Proxmox.ps1 -Force
```

If you get a *"running scripts is disabled"* error:

```powershell
powershell -ExecutionPolicy Bypass -File .\Remove-VMwareTools-Proxmox.ps1
```

### Option B — for non‑technical users (double‑click)

Use the included **`Run-VMwareCleanup.cmd`** launcher. Keep it in the same folder as
the `.ps1`. It:

1. Auto‑requests Administrator rights (UAC prompt)
2. Bypasses the PowerShell execution policy
3. Asks one simple Y/N confirmation
4. Runs the cleanup and keeps the window open so the report can be read

Then **reboot** the VM.

---

## Parameters

| Parameter           | Description                                                                 |
|---------------------|-----------------------------------------------------------------------------|
| `-DryRun`           | Report what would be removed without changing anything.                     |
| `-Force`            | Skip the interactive confirmation prompt (unattended).                       |
| `-SkipMsiUninstall` | Don't attempt `msiexec /x` first; go straight to manual cleanup.            |
| `-SkipDrivers`      | Only clean services / registry / files; leave drivers and ghost devices.    |
| `-LogPath <path>`   | Override the log file location (defaults to the system‑drive root).         |

---

## What it does (in order)

1. **Builds the protected‑driver list** from all present devices (the safety guard).
2. **Clean MSI uninstall** via `msiexec /x {GUID} /qn /norestart`, if VMware Tools is
   still registered.
3. **Stops & deletes services** matching `VMware*` plus known names — except any that
   are still in use. (Uses `Remove-Service`, or `sc.exe delete` on PowerShell 5.1.)
4. **Removes registry keys**: Installer Products/Features, the Uninstall key, and
   `HKLM\SOFTWARE\VMware, Inc.` (incl. WOW6432Node).
5. **Removes VMware autostart (`Run`) values.**
6. **Deletes folders**: `Program Files\VMware`, `Common Files\VMware`, `ProgramData\VMware`.
7. **Driver cleanup** (unless `-SkipDrivers`):
   - Orphaned VMware kernel‑driver service keys under `...\CurrentControlSet\Services`
   - VMware OEM driver packages in the driver store (`pnputil /delete-driver`)
   - Ghost (non‑present) VMware devices (vendor ID `15AD`)
8. **Prints and saves a full report.**

### Robust registry deletion

Registry keys can be stubborn. The script deletes them in four escalating tiers:

1. `Remove-Item` (fast)
2. `reg.exe delete /f` — handles the long‑standing *"Cannot delete a subkey tree"*
   `Remove-Item` bug
3. `reg.exe delete /f` **as `NT AUTHORITY\SYSTEM`** (via a throwaway scheduled task) —
   handles SYSTEM‑owned subkeys such as a service's `\Enum` subkey, where
   Administrators only have *Read* but SYSTEM has *Full Control*
4. **Take ownership + delete in‑process** — for subkeys owned by
   `TrustedInstaller` where even SYSTEM gets *Access denied*. The script enables
   `SeTakeOwnershipPrivilege`, recursively takes ownership and grants Full
   Control, then deletes the tree (e.g. the `vm3dmp_loader` service key).

### Locked files

If a file is still locked (e.g. `vmStatsProvider.dll` held by a performance‑counter
host), the script schedules it for deletion on the **next reboot** (`MoveFileEx`
with `MOVEFILE_DELAY_UNTIL_REBOOT`) instead of failing, and reports it under
*Scheduled for deletion on REBOOT*.

### Always finishes & stays open

The whole run is wrapped so the **final report always prints** even if a step
throws, ending with a one‑line summary — `Removed / Errors / Skipped / Reboot‑pending` —
and a *Press Enter to close* prompt (suppressed with `-NoPause`, which the `.cmd`
launcher passes because it keeps its own window open).

---

## Output

At the end you get a colour‑coded console report plus two files on the system drive:

- `VMwareTools-Removal-<timestamp>.log` — line‑by‑line log
- `VMwareTools-Removal-<timestamp>.report.txt` — structured summary

The report is grouped into: services removed, registry keys removed, folders removed,
autostart values removed, drivers removed, ghost devices removed, **items skipped
because they were still in use** (yellow), and **failures** (red).

If something was skipped as *in use*, it means the VM still boots/networks on a VMware
virtual device — switch the Proxmox disk to VirtIO‑SCSI/SATA and the NIC to
VirtIO/e1000, reboot, then re‑run for a fully clean result.

### Example

```
2026-06-25 01:14:30 [INFO ] Indexed 36 in-use device drivers (these are protected).
2026-06-25 01:14:39 [OK   ] Removed driver service key 'pvscsi'.
2026-06-25 01:14:40 [OK   ] Removed driver service key 'vmci'.
2026-06-25 01:14:42 [OK   ] Removed ghost device: vmxnet3 Ethernet Adapter
2026-06-25 01:23:25 [OK   ] Completed with no failures.
2026-06-25 01:23:25 [OK   ] REBOOT the VM to complete removal.
```

---

## Notes & safety

- Take a **Proxmox snapshot** before running if you want a rollback point.
- The script is **idempotent** — safe to run multiple times. Already‑removed items are
  reported as *not found* and skipped.
- It only ever targets VMware components and protected in‑use drivers are never touched,
  so it will not break a running Windows install.
- A **reboot** is required to finalise removal.

---

## Changelog

### 1.0.1
- Tier 4 registry deletion: take ownership of `TrustedInstaller`‑owned subkeys
  (fixes `vm3dmp_loader` that even SYSTEM could not remove)
- Locked files are scheduled for deletion on reboot via `MoveFileEx` instead of failing
- Main body wrapped in `try/finally` so the report always prints; added a one‑line
  count summary and an end‑of‑run pause (with `-NoPause` for wrappers)
- Script version is now shown in the log, the console report and the report file

### 1.0.0
- Initial release: safe, in‑use‑driver‑protected VMware Tools cleanup with a
  three‑tier registry delete, driver/ghost‑device removal, and reporting

## License

MIT. Use at your own risk; no warranty. Test on a non‑production VM first.

Based on prior work by [broestls](https://gist.github.com/broestls/f872872a00acee2fca02017160840624).
