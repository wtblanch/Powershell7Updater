[CmdletBinding()]
param()

function Test-IsWindows {
    return $env:OS -eq 'Windows_NT' -or
        [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
}

function Get-ProgramFilesPath {
    if ($env:ProgramW6432) {
        return $env:ProgramW6432
    }
    return $env:ProgramFiles
}

function Assert-Admin {
    param (
        [Parameter(Mandatory)]
        [string]$ScriptPath
    )

    $principal = [Security.Principal.WindowsPrincipal]::new(
        [Security.Principal.WindowsIdentity]::GetCurrent()
    )
    $isAdmin = $principal.IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )

    if ($isAdmin) {
        return
    }

    if (-not (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) {
        throw "Cannot determine the script path for elevation."
    }

    Write-Output 'Administrator access is required. Requesting elevation...'
    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = if ($env:PROCESSOR_ARCHITEW6432) {
        Join-Path $env:SystemRoot 'Sysnative\WindowsPowerShell\v1.0\powershell.exe'
    } else {
        Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    }
    $startInfo.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$ScriptPath`""
    $startInfo.Verb = 'runas'
    $startInfo.UseShellExecute = $true

    try {
        [Diagnostics.Process]::Start($startInfo) | Out-Null
    } catch {
        throw "Elevation was canceled or failed: $_"
    }

    exit 0
}

function Get-LatestPowerShellRelease {
    $apiUrl = 'https://api.github.com/repos/PowerShell/PowerShell/releases/latest'

    try {
        $release = Invoke-RestMethod -Uri $apiUrl -UseBasicParsing
    } catch {
        throw "Failed to retrieve the latest PowerShell release: $_"
    }

    $msiAsset = $release.assets |
        Where-Object {
            $_.name -match '^PowerShell-(?<version>\d+\.\d+\.\d+)-win-x64\.msi$'
        } |
        Select-Object -First 1
    $zipAsset = $release.assets |
        Where-Object {
            $_.name -match '^PowerShell-(?<version>\d+\.\d+\.\d+)-win-x64\.zip$'
        } |
        Select-Object -First 1
    $asset = if ($null -ne $msiAsset) { $msiAsset } else { $zipAsset }

    if ($null -eq $asset) {
        throw 'The latest PowerShell release does not contain a Windows x64 MSI or ZIP package.'
    }

    $versionMatch = [regex]::Match(
        $asset.name,
        '^PowerShell-(?<version>\d+\.\d+\.\d+)-win-x64\.(?<extension>msi|zip)$'
    )
    $hashAsset = $release.assets |
        Where-Object name -EQ 'hashes.sha256' |
        Select-Object -First 1
    if ($null -eq $hashAsset) {
        throw 'The latest PowerShell release does not publish a checksum file.'
    }

    return [PSCustomObject]@{
        Version       = [version]$versionMatch.Groups['version'].Value
        PackageType   = $versionMatch.Groups['extension'].Value
        PackageName   = $asset.name
        Url           = $asset.browser_download_url
        ChecksumUrl   = $hashAsset.browser_download_url
    }
}

function Get-InstalledPowerShell7Version {
    $pwshPath = Join-Path (Get-ProgramFilesPath) 'PowerShell\7\pwsh.exe'
    if (-not (Test-Path -LiteralPath $pwshPath -PathType Leaf)) {
        return $null
    }

    try {
        $output = & $pwshPath -NoLogo -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'
        return [version]($output | Select-Object -First 1)
    } catch {
        Write-Warning "The PowerShell 7 executable exists but could not be run: $_"
        return $null
    }
}

function Install-PowerShell7 {
    param (
        [Parameter(Mandatory)]
        [string]$PackageUrl,

        [Parameter(Mandatory)]
        [ValidateSet('msi', 'zip')]
        [string]$PackageType,

        [Parameter(Mandatory)]
        [string]$PackageName,

        [Parameter(Mandatory)]
        [string]$ChecksumUrl
    )

    $packagePath = Join-Path $env:TEMP $PackageName
    $checksumPath = Join-Path $env:TEMP 'PowerShell7Setup.sha256'
    $stagingPath = Join-Path $env:TEMP 'PowerShell7Setup'
    $installPath = Join-Path (Get-ProgramFilesPath) 'PowerShell\7'
    $backupPath = Join-Path $env:TEMP ('PowerShell7Backup-{0}' -f [Guid]::NewGuid())
    $createdBackup = $false
    $startedInstall = $false
    Write-Output "Downloading $PackageUrl..."

    try {
        Invoke-WebRequest -Uri $PackageUrl -OutFile $packagePath -UseBasicParsing

        Invoke-WebRequest -Uri $ChecksumUrl -OutFile $checksumPath -UseBasicParsing
        $checksumBytes = [IO.File]::ReadAllBytes($checksumPath)
        $checksumText = if (
            $checksumBytes.Length -ge 2 -and $checksumBytes[0] -eq 0xff -and $checksumBytes[1] -eq 0xfe
        ) {
            [Text.Encoding]::Unicode.GetString($checksumBytes)
        } else {
            [Text.Encoding]::UTF8.GetString($checksumBytes)
        }
        $checksumMatch = [regex]::Match(
            $checksumText,
            '(?im)^(?<hash>[a-f0-9]{64})\s+\*?' + [regex]::Escape($PackageName) + '\s*$'
        )
        if (-not $checksumMatch.Success) {
            throw "No checksum was published for $PackageName."
        }

        $actualHash = (Get-FileHash -LiteralPath $packagePath -Algorithm SHA256).Hash
        if ($actualHash -ne $checksumMatch.Groups['hash'].Value) {
            throw "The downloaded package checksum for $PackageName does not match."
        }

        if ($PackageType -eq 'msi') {
            Write-Output 'Running the PowerShell 7 MSI installer...'
            $process = Start-Process `
                -FilePath 'msiexec.exe' `
                -ArgumentList @('/i', "`"$packagePath`"", '/quiet', '/norestart') `
                -Wait `
                -PassThru

            if ($process.ExitCode -notin 0, 1641, 3010) {
                throw "The installer exited with code $($process.ExitCode)."
            }

            if ($process.ExitCode -in 1641, 3010) {
                Write-Warning 'PowerShell 7 was installed, but a restart is required.'
            }
        } else {
            $expandedHost = (Resolve-Path $PSHOME).Path.TrimEnd('\')
            $expandedInstallPath = (Get-Item $installPath -ErrorAction SilentlyContinue).FullName
            if ($expandedInstallPath -and
                $expandedHost.Equals($expandedInstallPath.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
                throw 'Run this ZIP-based update from Windows PowerShell 5.1 because the current PowerShell 7 process is using the destination directory.'
            }

            Write-Output 'Installing the PowerShell 7 ZIP package...'
            Remove-Item -LiteralPath $stagingPath -Recurse -Force -ErrorAction SilentlyContinue
            New-Item -ItemType Directory -Path $stagingPath -Force | Out-Null
            Expand-Archive -LiteralPath $packagePath -DestinationPath $stagingPath -Force

            if (-not (Test-Path -LiteralPath (Join-Path $stagingPath 'pwsh.exe') -PathType Leaf)) {
                throw 'The downloaded ZIP package does not contain pwsh.exe at its root.'
            }

            if (Test-Path -LiteralPath $installPath) {
                Move-Item -LiteralPath $installPath -Destination $backupPath
                $createdBackup = $true
            }

            $startedInstall = $true
            New-Item -ItemType Directory -Path $installPath -Force | Out-Null
            Get-ChildItem -LiteralPath $stagingPath -Force |
                Move-Item -Destination $installPath -Force

            $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
            $pathEntries = @($machinePath -split ';' | Where-Object { $_ })
            if ($pathEntries -notcontains $installPath) {
                [Environment]::SetEnvironmentVariable(
                    'Path',
                    (($pathEntries + $installPath) -join ';'),
                    'Machine'
                )
            }
        }

        Write-Output 'PowerShell 7 installed successfully.'
    } catch {
        if ($PackageType -eq 'zip') {
            if ($createdBackup) {
                Remove-Item -LiteralPath $installPath -Recurse -Force -ErrorAction SilentlyContinue
                Move-Item -LiteralPath $backupPath -Destination $installPath
            } elseif ($startedInstall) {
                Remove-Item -LiteralPath $installPath -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        throw "PowerShell 7 installation failed: $_"
    } finally {
        Remove-Item -LiteralPath $packagePath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $checksumPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $stagingPath -Recurse -Force -ErrorAction SilentlyContinue
        if ($createdBackup -and (Test-Path -LiteralPath $backupPath)) {
            Remove-Item -LiteralPath $backupPath -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

if (-not (Test-IsWindows)) {
    throw 'This updater supports Windows only.'
}

if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64' -and $env:PROCESSOR_ARCHITEW6432 -ne 'AMD64') {
    throw 'This updater supports 64-bit Windows only.'
}

Assert-Admin -ScriptPath $PSCommandPath

$latestRelease = Get-LatestPowerShellRelease
$currentVersion = Get-InstalledPowerShell7Version

Write-Output "Current PowerShell 7 version: $(if ($null -eq $currentVersion) { 'not installed' } else { $currentVersion })"
Write-Output "Latest available version: $($latestRelease.Version)"

if ($null -eq $currentVersion -or $currentVersion -lt $latestRelease.Version) {
    Install-PowerShell7 `
        -PackageUrl $latestRelease.Url `
        -PackageType $latestRelease.PackageType `
        -PackageName $latestRelease.PackageName `
        -ChecksumUrl $latestRelease.ChecksumUrl
} elseif ($currentVersion -eq $latestRelease.Version) {
    Write-Output 'PowerShell 7 is already up to date.'
} else {
    Write-Output "Installed PowerShell 7 version $currentVersion is newer than the latest stable release."
}
