# PowerShell 7 Updater

This repository contains a standalone Windows updater and an Azure Automation
runbook for installing or updating the 64-bit stable release of PowerShell 7.

Both scripts query the latest GitHub release, prefer its `win-x64` MSI, and fall
back to the `win-x64` ZIP package when the release does not publish an MSI. They
verify the selected package against the release checksum, compare versions, and
install only when the installed version is older. Existing newer versions are
left unchanged.

## Requirements

- Windows x64
- Windows PowerShell 5.1 or PowerShell 7
- Internet access to `api.github.com` and `github.com`
- Local administrator rights to install software

## Standalone updater

Run `powershell7updater.ps1` from an elevated console:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\powershell7updater.ps1
```

The script requests elevation when it is not already running as an
administrator. It downloads the package to the temporary directory and removes
temporary files after the installation attempt. MSI installations run silently
and report an installer-requested restart. ZIP installations are staged and
placed in `$env:ProgramFiles\PowerShell\7`; the machine `PATH` is updated when
needed. Run from Windows PowerShell 5.1 when updating with a ZIP package,
because a currently running PowerShell 7 process may hold the destination files
open.

This script can be used interactively or from a scheduled task. A scheduled task
must run as a local administrator with the highest privileges enabled, because
an unattended task cannot approve a UAC prompt.

## Azure Automation runbook

`powershell7updaterrunbook.ps1` is intended for a **Windows Hybrid Runbook
Worker**. A standard Azure Automation cloud sandbox cannot update the
PowerShell installation on a separate machine.

Use a Windows PowerShell 5.1 Hybrid Runbook Worker for ZIP package updates. The
Hybrid Runbook Worker identity must:

- have local administrator rights;
- be able to execute `msiexec.exe`; and
- have outbound HTTPS access to the PowerShell GitHub release endpoints.

Import and schedule this script in Azure Automation, then assign the schedule
to the intended Hybrid Runbook Worker. The script fails explicitly when it is
run without administrator rights or on a non-Windows worker.

## Installation behavior

- The latest stable `PowerShell-<version>-win-x64.msi` asset is preferred.
- Releases without an MSI use `PowerShell-<version>-win-x64.zip`.
- Downloaded packages are verified with the release's `hashes.sha256` asset.
- ZIP updates back up the existing installation and restore it if installation
  fails.
- MSI exit code `3010` or `1641` is reported as a successful installation that
  requires a restart.
- Other nonzero MSI exit codes cause the script to fail.
- Preview and ARM64 releases are not installed.

This repository does not configure Log Analytics, publish an Automation
runbook, or include Bicep or ARM deployment templates.
