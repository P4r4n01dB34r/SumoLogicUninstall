#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Removes the Sumo Logic Installed Collector from a Windows host, even when
    uninstall.exe fails with "No JVM could be found on your system".

.DESCRIPTION
    1. Finds the install path and app ID from the registry (any drive), with the
       Windows service as a fallback.
    2. Runs the vendor uninstaller if a Java runtime is available.
    3. Removes whatever is left: service, processes, folder, registry entries.
    4. Verifies the result.

    Registry entries are deleted only after the service and the folder are gone,
    so a run that stops halfway can simply be repeated. Registry keys are
    exported before deletion.

    Does NOT touch the Sumo Logic OpenTelemetry Collector (OtelcolSumo) and does
    NOT delete the collector from the Sumo Logic portal.

.PARAMETER SkipVendorUninstaller
    Go straight to the manual cleanup without trying uninstall.exe.

.PARAMETER UninstallerTimeoutSec
    How long to wait for uninstall.exe before stopping it. Default 300.

.PARAMETER WorkDir
    Folder for the log and the registry backups.

.EXAMPLE
    .\Remove-SumoLogicCollector.ps1 -WhatIf
    Shows what would be removed without changing anything.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Remove-SumoLogicCollector.ps1

.NOTES
    Exit codes: 0 = removed or not installed (or -WhatIf), 1 = incomplete,
                2 = started from 32-bit PowerShell on 64-bit Windows.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch]$SkipVendorUninstaller,
    [ValidateRange(10, 3600)]
    [int]$UninstallerTimeoutSec = 300,
    [string]$WorkDir = (Join-Path $env:ProgramData 'SumoCollectorCleanup')
)

$ErrorActionPreference = 'Stop'

$ServiceName = 'sumo-collector'
$KnownAppId  = '7857-4527-9352-4688'   # install4j ID of the Sumo Logic Collector
$UninstallRoots = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
)

# ---------------------------------------------------------------- functions ---

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    if ($script:LogFile) {
        Add-Content -LiteralPath $script:LogFile -Value $line -WhatIf:$false -ErrorAction SilentlyContinue
    }
}

function Get-UninstallEntry {
    foreach ($root in $UninstallRoots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($key in Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue) {
            $name = $key.GetValue('DisplayName')
            if ($name -match '^Sumo Logic Collector\b') {
                [pscustomobject]@{
                    Id              = $key.PSChildName
                    DisplayName     = $name
                    InstallLocation = $key.GetValue('InstallLocation')
                    PSPath          = $key.PSPath
                    RegPath         = $key.Name
                }
            }
        }
    }
}

function Get-Install4jValue {
    param([string[]]$AppId)
    $keys = @(
        'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\ej-technologies\install4j\installations',
        'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\ej-technologies\install4j\installations'
    )
    # HKCU would be the wrong user when running as SYSTEM: check every loaded profile
    $keys += Get-ChildItem -LiteralPath 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue |
        Where-Object { $_.PSChildName -match '^S-1-5-21-[\d-]+$|^S-1-12-1-[\d-]+$|^S-1-5-18$' } |
        ForEach-Object { "Registry::HKEY_USERS\$($_.PSChildName)\Software\ej-technologies\install4j\installations" }

    foreach ($path in $keys) {
        $key = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
        if (-not $key) { continue }
        foreach ($id in $AppId) {
            foreach ($valueName in "instdir$id", "allinstdirs$id") {
                $data = $key.GetValue($valueName)
                if ($null -ne $data) {
                    [pscustomobject]@{ PSPath = $path; RegPath = $key.Name; Name = $valueName; Data = [string]$data }
                }
            }
        }
    }
}

function Get-ServiceInstallPath {
    $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='$ServiceName'" -ErrorAction SilentlyContinue
    if ($svc -and $svc.PathName -match '^\s*"?([A-Za-z]:\\.+?)\\[^\\"]+\.exe') {
        $dir = $Matches[1]
        # The executable may sit in a subfolder: climb to the folder holding .install4j
        $probe = $dir
        while ($probe -and $probe.Length -gt 3) {
            if (Test-Path -LiteralPath (Join-Path $probe '.install4j')) { return $probe }
            $probe = Split-Path -Path $probe -Parent
        }
        return $dir
    }
}

function Test-SafeInstallPath {
    # Guard for the recursive delete: the folder must really look like the collector
    param([string]$Path)
    if ($Path -notmatch '^[A-Za-z]:\\[^\\]') { return $false }
    if ($Path -match '["%]' -or $Path -match '(^|\\)\.\.?(\\|$)') { return $false }
    $leaf = ($Path -split '\\')[-1]
    if ($leaf -notmatch 'sumo') { return $false }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item -or -not $item.PSIsContainer) { return $false }
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
    if ($leaf -in 'Sumo Logic Collector', 'SumoCollector') { return $true }
    foreach ($marker in '.install4j', 'wrapper.exe', 'config\wrapper.conf') {
        if (Test-Path -LiteralPath (Join-Path $Path $marker)) { return $true }
    }
    return $false
}

function Test-JavaAvailable {
    param([string[]]$Path)
    foreach ($p in $Path) {
        if (Get-ChildItem -LiteralPath $p -Filter 'java.exe' -Recurse -File -ErrorAction SilentlyContinue |
                Select-Object -First 1) { return $true }
    }
    foreach ($javaHome in $env:EXE4J_JAVA_HOME, $env:JAVA_HOME) {
        if ($javaHome -and (Test-Path -LiteralPath "$javaHome\bin\java.exe")) { return $true }
    }
    return [bool](Get-Command -Name 'java.exe' -ErrorAction SilentlyContinue)
}

function Wait-Until {
    param([scriptblock]$Condition, [int]$TimeoutSec)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (& $Condition) { return $true }
        Start-Sleep -Seconds 1
    }
    return [bool](& $Condition)
}

function Test-ServiceExists {
    return [bool](Get-Service -Name $ServiceName -ErrorAction SilentlyContinue)
}

function Get-CollectorProcess {
    param([string[]]$Path)
    foreach ($proc in Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue) {
        foreach ($p in $Path) {
            if ($proc.ExecutablePath -and
                $proc.ExecutablePath.StartsWith("$p\", [StringComparison]::OrdinalIgnoreCase)) { $proc; break }
        }
    }
}

function Export-RegKey {
    param([string]$RegPath, [string]$Label)
    $file = Join-Path $WorkDir ('{0}-{1}.reg' -f $Label, (Get-Date -Format 'yyyyMMdd-HHmmssfff'))
    & reg.exe export $RegPath $file /y | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Registry backup failed for $RegPath" }
    Write-Log "Backup: $file"
}

# --------------------------------------------------------------------- main ---

if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    Write-Log 'Run this from 64-bit PowerShell: 32-bit PowerShell sees a different registry.' 'ERROR'
    exit 2
}

# Resolve a relative -WorkDir before changing location
$WorkDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkDir)
if (-not $WhatIfPreference) {
    New-Item -Path $WorkDir -ItemType Directory -Force | Out-Null
    $script:LogFile = Join-Path $WorkDir 'cleanup.log'
}
Set-Location -LiteralPath $env:SystemRoot   # never hold the install folder open

# --- 1. Discovery
$entries = @(Get-UninstallEntry)
$appIds  = @(@($entries | ForEach-Object { $_.Id }) + $KnownAppId | Select-Object -Unique)
$i4j     = @(Get-Install4jValue -AppId $appIds)
$hasService = Test-ServiceExists

$paths = @(
    @(
        $entries | ForEach-Object { $_.InstallLocation }
        $i4j | Where-Object { $_.Name -like 'instdir*' } | ForEach-Object { $_.Data }
        Get-ServiceInstallPath
    ) | Where-Object { $_ } |
        ForEach-Object { $_.Trim().Trim('"').TrimEnd('\') } |
        Sort-Object -Unique |
        Where-Object { Test-Path -LiteralPath $_ }
)

Write-Log "Host: $env:COMPUTERNAME"
if (-not $entries -and -not $i4j -and -not $hasService -and -not $paths) {
    Write-Log 'Sumo Logic Collector not found. Nothing to do.'
    exit 0
}
$entries | ForEach-Object { Write-Log "Found: $($_.DisplayName) [$($_.Id)]" }
$paths   | ForEach-Object { Write-Log "Install folder: $_" }
Write-Log "Service present: $hasService"

$safePaths = @($paths | Where-Object { Test-SafeInstallPath $_ })
$paths | Where-Object { $_ -notin $safePaths } | ForEach-Object {
    Write-Log "Folder does not look like a Sumo collector, it will NOT be deleted: $_" 'WARN'
}

# --- 2. Vendor uninstaller
if (-not $SkipVendorUninstaller) {
    foreach ($path in $safePaths) {
        $exe = Join-Path $path 'uninstall.exe'
        if (-not (Test-Path -LiteralPath $exe)) { continue }
        if (-not (Test-JavaAvailable $path)) {
            Write-Log 'No Java runtime found: skipping uninstall.exe, using manual cleanup.'
            continue
        }
        if (-not $PSCmdlet.ShouldProcess($exe, 'Run vendor uninstaller (-q -console)')) { continue }
        Write-Log "Running $exe -q -console"
        try {
            $proc = Start-Process -FilePath $exe -ArgumentList '-q', '-console' -PassThru -WindowStyle Hidden
            if ($proc.WaitForExit($UninstallerTimeoutSec * 1000)) {
                Write-Log 'uninstall.exe finished.'
                # install4j deletes its last files shortly after exiting
                Wait-Until { -not (Test-Path -LiteralPath (Join-Path $path '.install4j')) } 45 | Out-Null
            } else {
                Write-Log "uninstall.exe still running after $UninstallerTimeoutSec s: stopping it." 'WARN'
                Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
            }
        } catch {
            Write-Log "uninstall.exe failed: $($_.Exception.Message)" 'WARN'
        }
    }
}

# --- 3. Service and processes
$deleteService = (Test-ServiceExists) -and $PSCmdlet.ShouldProcess($ServiceName, 'Stop and delete service')
if ($deleteService) {
    if ((Get-Service -Name $ServiceName).Status -ne 'Stopped') {
        Write-Log "Stopping service $ServiceName"
        & sc.exe stop $ServiceName | Out-Null
        if (-not (Wait-Until { (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue).Status -in $null, 'Stopped' } 60)) {
            Write-Log 'Service did not stop within 60 s.' 'WARN'
        }
    }
}
foreach ($proc in @(if ($safePaths) { Get-CollectorProcess $safePaths })) {
    if ($PSCmdlet.ShouldProcess("$($proc.Name) (PID $($proc.ProcessId))", 'Stop process')) {
        Write-Log "Stopping $($proc.Name) (PID $($proc.ProcessId))"
        Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
    }
}
if ($deleteService) {
    Write-Log "Deleting service $ServiceName"
    & sc.exe delete $ServiceName | Out-Null
    Wait-Until { -not (Test-ServiceExists) } 15 | Out-Null
}

# --- 4. Folder
foreach ($path in $safePaths) {
    if (-not (Test-Path -LiteralPath $path)) { continue }
    if (-not $PSCmdlet.ShouldProcess($path, 'Delete folder, including config and logs')) { continue }
    Write-Log "Deleting $path"
    foreach ($attempt in 1..5) {
        # rmdir removes junctions without following them
        & cmd.exe /d /c "rmdir /s /q `"$path`" 2>nul" | Out-Null
        if (-not (Test-Path -LiteralPath $path)) { break }
        Start-Sleep -Seconds 3
    }
}

# --- 5. Registry, only once the service and every folder are gone
$leftPaths = @($paths | Where-Object { Test-Path -LiteralPath $_ })
if ($WhatIfPreference -or (-not (Test-ServiceExists) -and -not $leftPaths)) {
    foreach ($entry in Get-UninstallEntry) {
        if ($PSCmdlet.ShouldProcess($entry.RegPath, 'Delete registry key')) {
            try {
                Export-RegKey $entry.RegPath 'uninstall-key'
                Remove-Item -LiteralPath $entry.PSPath -Recurse -Force
                Write-Log "Deleted key $($entry.RegPath)"
            } catch { Write-Log $_.Exception.Message 'ERROR' }
        }
    }
    # Only Sumo's own values: the "installations" key is shared by other products
    foreach ($group in Get-Install4jValue -AppId $appIds | Group-Object -Property RegPath) {
        $exported = $false
        foreach ($value in $group.Group) {
            if ($PSCmdlet.ShouldProcess("$($value.RegPath) -> $($value.Name)", 'Delete registry value')) {
                try {
                    if (-not $exported) { Export-RegKey $value.RegPath 'install4j'; $exported = $true }
                    Remove-ItemProperty -LiteralPath $value.PSPath -Name $value.Name -Force
                    Write-Log "Deleted value $($value.Name) in $($value.RegPath)"
                } catch { Write-Log $_.Exception.Message 'ERROR' }
            }
        }
    }
} else {
    Write-Log 'Service or folder still present: registry left untouched so the script can be run again.' 'WARN'
}

# --- 6. Verification
if ($WhatIfPreference) {
    Write-Log 'WhatIf: nothing was changed.'
    exit 0
}
$problems = @()
if (Test-ServiceExists) { $problems += "service $ServiceName (a reboot may be needed)" }
$problems += @($paths | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { "folder $_" })
$problems += @(Get-UninstallEntry | ForEach-Object { "key $($_.RegPath)" })
$problems += @(Get-Install4jValue -AppId $appIds | ForEach-Object { "value $($_.Name) in $($_.RegPath)" })

if ($problems) {
    $problems | ForEach-Object { Write-Log "Still present: $_" 'ERROR' }
    Write-Log 'RESULT: INCOMPLETE' 'ERROR'
    exit 1
}
Write-Log 'RESULT: REMOVED. Remember to delete the collector in the Sumo Logic portal.'
exit 0
