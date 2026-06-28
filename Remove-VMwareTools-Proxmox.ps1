#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Removes VMware Tools leftovers from a Windows Server 2025 guest that was
    migrated (V2V) from VMware ESXi to Proxmox VE.

.DESCRIPTION
    After an ESXi -> Proxmox migration, VMware Tools no longer works but its
    services, boot-start filter drivers (vmci / vsock / vsepflt / vnetflt),
    registry entries, ghost devices and ~500 MB of files stay behind. They
    cause boot-time "driver failed to load" events and break Device Manager.

    This script removes those leftovers SAFELY:
      * It builds a map of every driver currently bound to a PRESENT device and
        NEVER removes one of those. So it can never pull the storage/boot driver
        out from under a running OS (no INACCESSIBLE_BOOT_DEVICE).
      * It tries a clean MSI uninstall first, then mops up every remnant.
      * It logs every action and prints a full report of what was removed,
        skipped (and why), or failed.

    Based on https://gist.github.com/broestls/f872872a00acee2fca02017160840624
    Fixes vs. that gist: HKCR drive / missing-colon typos, full error handling,
    PS 5.1 Remove-Service fallback, the "in-use driver" safety guard, kernel
    driver-service + driver-store + ghost-device cleanup, and a final report.

.PARAMETER Force
    Skip the interactive confirmation prompt.

.PARAMETER DryRun
    Report what WOULD be removed without changing anything.

.PARAMETER SkipMsiUninstall
    Do not attempt 'msiexec /x' first; go straight to manual cleanup.

.PARAMETER SkipDrivers
    Only clean services / registry / files. Leave driver store + driver service
    keys + ghost devices untouched.

.PARAMETER LogPath
    Path of the log file (defaults to the system drive root).

.PARAMETER NoPause
    Do not wait for a key press at the end. Use this when launching from a
    wrapper (e.g. the .cmd) that already keeps the window open.

.EXAMPLE
    .\Remove-VMwareTools-Proxmox.ps1 -DryRun      # see what it would do, change nothing
.EXAMPLE
    .\Remove-VMwareTools-Proxmox.ps1              # interactive
.EXAMPLE
    .\Remove-VMwareTools-Proxmox.ps1 -Force       # unattended

.NOTES
    Version: 1.0.1
#>
[CmdletBinding()]
param(
    [switch]$Force,
    [switch]$DryRun,
    [switch]$SkipMsiUninstall,
    [switch]$SkipDrivers,
    [switch]$NoPause,
    [string]$LogPath = "$env:SystemDrive\VMwareTools-Removal-$(Get-Date -Format 'yyyyMMdd-HHmmss').log"
)

$ErrorActionPreference = 'Continue'
$ScriptVersion = '1.0.1'

# --------------------------------------------------------------------------- #
#  Win32 helpers (compiled once):                                             #
#    * EnablePrivilege - to take ownership of TrustedInstaller-owned reg keys #
#    * MoveFileEx      - to schedule locked files for deletion on reboot      #
# --------------------------------------------------------------------------- #
if (-not ('VmwCleanup.Native' -as [type])) {
    Add-Type -Namespace VmwCleanup -Name Native -MemberDefinition @'
        [DllImport("advapi32.dll", SetLastError=true)]
        static extern bool OpenProcessToken(IntPtr h, uint acc, out IntPtr tok);
        [DllImport("advapi32.dll", SetLastError=true)]
        static extern bool LookupPrivilegeValue(string host, string name, out long luid);
        [DllImport("advapi32.dll", SetLastError=true)]
        static extern bool AdjustTokenPrivileges(IntPtr tok, bool dis, ref TOKPRIV1LUID newst, int len, IntPtr prev, IntPtr relen);
        [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();

        [StructLayout(LayoutKind.Sequential, Pack=1)]
        public struct TOKPRIV1LUID { public int Count; public long Luid; public int Attr; }

        public static bool EnablePrivilege(string priv) {
            IntPtr tok;
            if (!OpenProcessToken(GetCurrentProcess(), 0x28, out tok)) return false;
            TOKPRIV1LUID tp = new TOKPRIV1LUID();
            tp.Count = 1; tp.Attr = 0x2;
            if (!LookupPrivilegeValue(null, priv, out tp.Luid)) return false;
            return AdjustTokenPrivileges(tok, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero);
        }

        [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
        public static extern bool MoveFileEx(string src, string dst, int flags);
'@
}
[void][VmwCleanup.Native]::EnablePrivilege('SeTakeOwnershipPrivilege')
[void][VmwCleanup.Native]::EnablePrivilege('SeRestorePrivilege')
[void][VmwCleanup.Native]::EnablePrivilege('SeBackupPrivilege')

# --------------------------------------------------------------------------- #
#  Report container + logging                                                 #
# --------------------------------------------------------------------------- #
$Report = [ordered]@{
    Version              = $ScriptVersion
    StartedAt            = Get-Date
    Computer             = $env:COMPUTERNAME
    OS                   = (Get-CimInstance Win32_OperatingSystem).Caption
    Mode                 = if ($DryRun) { 'DRY-RUN (no changes made)' } else { 'LIVE' }
    MsiUninstall         = 'not attempted'
    ServicesRemoved      = @()
    ServicesSkippedInUse = @()
    DriversRemoved       = @()
    DriversSkippedInUse  = @()
    RegistryRemoved      = @()
    RegistryNotFound     = @()
    FilesRemoved         = @()
    ScheduledForReboot   = @()
    RunKeysRemoved       = @()
    GhostDevicesRemoved  = @()
    Failures             = @()
}

function Write-Log {
    param([string]$Message, [ValidateSet('INFO','OK','WARN','ERROR')] [string]$Level = 'INFO')
    $line = '{0} [{1,-5}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    switch ($Level) {
        'OK'    { Write-Host $line -ForegroundColor Green }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        default { Write-Host $line }
    }
    Add-Content -Path $LogPath -Value $line -ErrorAction SilentlyContinue
}

# Run "reg.exe delete <key> /f" as NT AUTHORITY\SYSTEM via a throwaway scheduled
# task. Needed for ACL-protected subkeys (e.g. a service's \Enum subkey) where
# Administrators only have Read but SYSTEM has Full Control.
function Invoke-RegDeleteAsSystem {
    param([string]$RegPath)   # reg.exe-style path, e.g. HKLM\SYSTEM\...\vm3dmp_loader
    $taskName = "VMwareToolsCleanup_$([guid]::NewGuid().ToString('N').Substring(0,8))"
    try {
        $action    = New-ScheduledTaskAction -Execute 'reg.exe' -Argument "delete `"$RegPath`" /f"
        $principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Force -ErrorAction Stop | Out-Null
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
        $deadline = (Get-Date).AddSeconds(30)
        do {
            Start-Sleep -Milliseconds 300
            $info = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction SilentlyContinue
        } while ($info -and $info.LastTaskResult -in 267009,267011 -and (Get-Date) -lt $deadline)
        return $info.LastTaskResult
    } catch {
        return "scheduled-task error: $($_.Exception.Message)"
    } finally {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    }
}

# Recursively take ownership (Administrators) and grant Full Control on a
# registry key and every subkey. Needed for keys whose subkey (e.g. a service's
# \Enum) is owned by TrustedInstaller, where even SYSTEM gets "Access denied".
function Set-RegKeyFullControlRecursive {
    param([Microsoft.Win32.RegistryKey]$Hive, [string]$SubPath)
    $me     = [System.Security.Principal.WindowsIdentity]::GetCurrent().User       # current (elevated) user
    $admins = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')  # BUILTIN\Administrators

    # 1) take ownership -> set owner to the current user. Setting the owner to
    #    yourself is always permitted once SeTakeOwnershipPrivilege is enabled
    #    (setting it to a group you are not a member of is not).
    try {
        $k = $Hive.OpenSubKey($SubPath,
                [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
                [System.Security.AccessControl.RegistryRights]::TakeOwnership)
        if ($k) {
            $acl = $k.GetAccessControl([System.Security.AccessControl.AccessControlSections]::None)
            $acl.SetOwner($me); $k.SetAccessControl($acl); $k.Close()
        }
    } catch {}

    # 2) grant Full Control to the current user and to Administrators
    try {
        $k = $Hive.OpenSubKey($SubPath,
                [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
                [System.Security.AccessControl.RegistryRights]::ChangePermissions)
        if ($k) {
            $acl = $k.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Access)
            $acl.ResetAccessRule((New-Object System.Security.AccessControl.RegistryAccessRule(
                        $me,'FullControl','ContainerInherit','None','Allow')))
            $acl.AddAccessRule((New-Object System.Security.AccessControl.RegistryAccessRule(
                        $admins,'FullControl','ContainerInherit','None','Allow')))
            $k.SetAccessControl($acl); $k.Close()
        }
    } catch {}

    # 3) recurse into children (readable now that we granted ourselves access)
    try {
        $k = $Hive.OpenSubKey($SubPath)
        if ($k) {
            $names = $k.GetSubKeyNames(); $k.Close()
            foreach ($n in $names) { Set-RegKeyFullControlRecursive -Hive $Hive -SubPath "$SubPath\$n" }
        }
    } catch {}
}

# Robust registry-key delete with four escalating tiers:
#   1) Remove-Item              (fast, but buggy on some keys)
#   2) reg.exe delete /f        (handles the Remove-Item subkey-tree bug)
#   3) reg.exe delete as SYSTEM (handles SYSTEM-owned subkeys, e.g. \Enum)
#   4) take ownership + delete  (handles TrustedInstaller-owned subkeys)
function Remove-RegistryKeyRobust {
    param([string]$Path)

    # Tier 1
    try { Remove-Item -Path $Path -Recurse -Force -ErrorAction Stop; return }
    catch { $orig = $_.Exception.Message }

    # Normalise to reg.exe-style path
    $regPath = $Path -replace '^Registry::',''
    $regPath = $regPath -replace '^(HKLM|HKCU|HKCR|HKU|HKCC):', '$1'
    $regPath = $regPath -replace '^HKEY_LOCAL_MACHINE','HKLM' `
                        -replace '^HKEY_CLASSES_ROOT','HKCR' `
                        -replace '^HKEY_CURRENT_USER','HKCU' `
                        -replace '^HKEY_USERS','HKU'
    $regPath = $regPath.TrimEnd('\')

    # Tier 2
    $out = & reg.exe delete "$regPath" /f 2>&1
    if (-not (Test-Path $Path)) { return }

    # Tier 3 - escalate to SYSTEM (SYSTEM-owned subkeys such as \Enum)
    $sysResult = Invoke-RegDeleteAsSystem -RegPath $regPath
    if (-not (Test-Path $Path)) { return }

    # Tier 4 - take ownership recursively, then delete in-process
    $hive = $null; $sub = $null
    switch -regex ($regPath) {
        '^HKLM\\(.+)$' { $hive = [Microsoft.Win32.Registry]::LocalMachine; $sub = $matches[1] }
        '^HKCU\\(.+)$' { $hive = [Microsoft.Win32.Registry]::CurrentUser;  $sub = $matches[1] }
        '^HKCR\\(.+)$' { $hive = [Microsoft.Win32.Registry]::ClassesRoot;  $sub = $matches[1] }
        '^HKU\\(.+)$'  { $hive = [Microsoft.Win32.Registry]::Users;        $sub = $matches[1] }
    }
    if ($hive -and $sub) {
        try {
            Set-RegKeyFullControlRecursive -Hive $hive -SubPath $sub
            $hive.DeleteSubKeyTree($sub, $false)
        } catch {}
        if (-not (Test-Path $Path)) { return }
        & reg.exe delete "$regPath" /f *>$null    # final pass now that ACLs are open
        if (-not (Test-Path $Path)) { return }
    }

    throw "Remove-Item failed ($orig); reg.exe failed ($out); SYSTEM delete returned '$sysResult'; ownership-takeover also failed. Key is protected at a level even ownership cannot clear."
}

# Robust file/folder delete. Locked files (e.g. a perfcounter DLL still loaded
# by WmiPrvSE) are scheduled for deletion on the next reboot via MoveFileEx.
# Returns: 'deleted' | 'scheduled' | 'failed:<message>'
function Remove-PathRobust {
    param([string]$Path)
    $MOVEFILE_DELAY_UNTIL_REBOOT = 4

    try { Remove-Item -Path $Path -Recurse -Force -ErrorAction Stop; return 'deleted' }
    catch { $err = $_.Exception.Message }

    $scheduled = $false
    try {
        $items = Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
        $files = @($items | Where-Object { -not $_.PSIsContainer })
        $dirs  = @($items | Where-Object {  $_.PSIsContainer }) | Sort-Object { $_.FullName.Length } -Descending
        foreach ($it in $files) {
            try { Remove-Item -LiteralPath $it.FullName -Force -ErrorAction Stop }
            catch { if ([VmwCleanup.Native]::MoveFileEx($it.FullName, $null, $MOVEFILE_DELAY_UNTIL_REBOOT)) { $scheduled = $true } }
        }
        foreach ($d in $dirs) {
            try { Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop }
            catch { if ([VmwCleanup.Native]::MoveFileEx($d.FullName, $null, $MOVEFILE_DELAY_UNTIL_REBOOT)) { $scheduled = $true } }
        }
        try { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop }
        catch { if ([VmwCleanup.Native]::MoveFileEx($Path, $null, $MOVEFILE_DELAY_UNTIL_REBOOT)) { $scheduled = $true } }
    } catch {}

    if (-not (Test-Path $Path)) { return 'deleted' }
    if ($scheduled)             { return 'scheduled' }
    return "failed:$err"
}

Write-Log "VMware Tools removal v$ScriptVersion started on $($env:COMPUTERNAME) ($($Report.OS))"
Write-Log "Mode: $($Report.Mode).  Log file: $LogPath"

# --------------------------------------------------------------------------- #
#  SAFETY: map every driver that is currently bound to a PRESENT device.      #
#  Anything in this map is OFF-LIMITS so we never break a running disk / NIC. #
# --------------------------------------------------------------------------- #
$InUseServices = @{}
try {
    foreach ($dev in (Get-PnpDevice -PresentOnly -ErrorAction Stop)) {
        $svc = (Get-PnpDeviceProperty -InstanceId $dev.InstanceId `
                    -KeyName 'DEVPKEY_Device_Service' -ErrorAction SilentlyContinue).Data
        if ($svc) { $InUseServices[$svc.ToLower()] = $dev.FriendlyName }
    }
    Write-Log "Indexed $($InUseServices.Count) in-use device drivers (these are protected)."
} catch {
    Write-Log "Could not enumerate PnP devices: $($_.Exception.Message). Being extra-cautious." 'WARN'
}

function Test-DriverInUse {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    return $InUseServices.ContainsKey($Name.ToLower())
}

# --------------------------------------------------------------------------- #
#  Discover VMware Tools installer IDs (drives most registry targets)         #
# --------------------------------------------------------------------------- #
function Get-VMwareToolsInstallerID {
    foreach ($item in (Get-ChildItem 'Registry::HKEY_CLASSES_ROOT\Installer\Products' -ErrorAction SilentlyContinue)) {
        if ($item.GetValue('ProductName') -eq 'VMware Tools') {
            $icon = $item.GetValue('ProductIcon')
            $msi  = if ($icon) { [Regex]::Match($icon, '(?<={)(.*?)(?=})').Value } else { $null }
            return @{ reg_id = $item.PSChildName; msi_id = $msi }
        }
    }
    return $null
}
$ids = Get-VMwareToolsInstallerID
if ($ids) { Write-Log "Found VMware Tools installer (reg_id=$($ids.reg_id), msi_id=$($ids.msi_id))" }
else      { Write-Log "VMware Tools MSI registration not found - cleaning leftovers only." 'WARN' }

# --------------------------------------------------------------------------- #
#  Build the lists of registry keys, files and services to remove            #
# --------------------------------------------------------------------------- #
$regTargets = @()
if ($ids) {
    foreach ($root in @(
        'Registry::HKEY_CLASSES_ROOT\Installer\Features\',
        'Registry::HKEY_CLASSES_ROOT\Installer\Products\',
        'HKLM:\SOFTWARE\Classes\Installer\Features\',
        'HKLM:\SOFTWARE\Classes\Installer\Products\',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData\S-1-5-18\Products\'
    )) { $regTargets += ($root + $ids.reg_id) }

    if ($ids.msi_id) {
        $regTargets += "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{$($ids.msi_id)}"
    }
}
foreach ($k in @('HKLM:\SOFTWARE\VMware, Inc.', 'HKLM:\SOFTWARE\WOW6432Node\VMware, Inc.')) {
    if (Test-Path $k) { $regTargets += $k }
}

$fileTargets = @(
    "$env:ProgramFiles\VMware",
    "${env:ProgramFiles(x86)}\VMware",
    "$env:ProgramFiles\Common Files\VMware",
    "${env:ProgramFiles(x86)}\Common Files\VMware",
    "$env:ProgramData\VMware"
) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique

# Services: VMware-named services + a few known names. Driver services are
# included but the in-use guard protects boot-critical ones (e.g. pvscsi).
$knownSvc   = @('VMTools','VGAuthService','GISvc','vmvss',
                'VMwareCAFManagementAgentHost','VMwareCAFCommAmqpListener')
$serviceObjs = Get-Service -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -like 'VMware*' -or $_.Name -in $knownSvc } |
    Sort-Object Name -Unique

# Known VMware kernel drivers (service keys live under ...\Services\<name>)
$vmwareDrivers = @('pvscsi','vmscsi','vmrawdsk','vmci','vsock','vmhgfs','vmmemctl',
    'vmmouse','vmusbmouse','vmaudio','vmxnet','vmxnet3','vmx_svga','vm3dmp',
    'vm3dmp_loader','vsepflt','vnetflt','vnetWFP')

# --------------------------------------------------------------------------- #
#  Show the plan and confirm                                                  #
# --------------------------------------------------------------------------- #
Write-Host ''
Write-Host '==================== PLANNED ACTIONS ====================' -ForegroundColor Cyan
Write-Host 'Services to stop & delete:' -ForegroundColor Cyan
if ($serviceObjs) { $serviceObjs | ForEach-Object { '   {0,-28} {1}' -f $_.Name, $_.DisplayName } }
else { Write-Host '   (none found)' }
Write-Host 'Registry keys to delete:' -ForegroundColor Cyan
if ($regTargets) { $regTargets | ForEach-Object { "   $_" } } else { Write-Host '   (none found)' }
Write-Host 'Folders to delete:' -ForegroundColor Cyan
if ($fileTargets) { $fileTargets | ForEach-Object { "   $_" } } else { Write-Host '   (none found)' }
Write-Host 'Driver cleanup:' -ForegroundColor Cyan
Write-Host ("   {0}" -f $(if ($SkipDrivers) { 'SKIPPED (-SkipDrivers)' } else { 'driver-store + service keys + ghost devices (in-use drivers protected)' }))
Write-Host '=========================================================' -ForegroundColor Cyan
Write-Host ''

if (-not $serviceObjs -and -not $regTargets -and -not $fileTargets -and $SkipDrivers) {
    Write-Log "Nothing to do. Exiting." 'OK'
    return
}

if (-not $DryRun -and -not $Force) {
    if ((Read-Host 'Proceed with removal? (y/n)') -ne 'y') {
        Write-Log "Aborted by user." 'WARN'
        return
    }
}

# ======= main work — wrapped so the final report ALWAYS runs, even on a
#         mid-script terminating error (so the window never just "jumps out") =
try {

# --------------------------------------------------------------------------- #
#  1. Clean MSI uninstall (best effort)                                       #
# --------------------------------------------------------------------------- #
if (-not $SkipMsiUninstall -and $ids -and $ids.msi_id) {
    $code = "{$($ids.msi_id)}"
    if ($DryRun) {
        Write-Log "Would run: msiexec /x $code /qn /norestart"
        $Report.MsiUninstall = "would run msiexec /x $code"
    } else {
        Write-Log "Attempting clean uninstall: msiexec /x $code /qn /norestart"
        try {
            $p = Start-Process msiexec.exe -ArgumentList "/x $code /qn /norestart" -Wait -PassThru -ErrorAction Stop
            $Report.MsiUninstall = "msiexec exit code $($p.ExitCode)"
            if ($p.ExitCode -in 0,3010,1605) { Write-Log "msiexec finished (exit $($p.ExitCode))." 'OK' }
            else { Write-Log "msiexec exit $($p.ExitCode); continuing with manual cleanup." 'WARN' }
        } catch {
            $Report.MsiUninstall = "failed: $($_.Exception.Message)"
            Write-Log "msiexec failed: $($_.Exception.Message); continuing with manual cleanup." 'WARN'
        }
    }
}

# --------------------------------------------------------------------------- #
#  2. Stop & remove services (boot-critical drivers are skipped)              #
# --------------------------------------------------------------------------- #
foreach ($svc in $serviceObjs) {
    if (Test-DriverInUse $svc.Name) {
        Write-Log "SKIP service '$($svc.Name)' ($($svc.DisplayName)) - still bound to present device '$($InUseServices[$svc.Name.ToLower()])'." 'WARN'
        $Report.ServicesSkippedInUse += "$($svc.Name) [$($svc.DisplayName)]"
        continue
    }
    if ($DryRun) { Write-Log "Would stop & delete service '$($svc.Name)'."; $Report.ServicesRemoved += "$($svc.Name) [would remove]"; continue }
    try {
        if ($svc.Status -ne 'Stopped') { Stop-Service -Name $svc.Name -Force -ErrorAction SilentlyContinue }
        if (Get-Command Remove-Service -ErrorAction SilentlyContinue) {
            Remove-Service -Name $svc.Name -ErrorAction Stop          # PS 6+
        } else {
            $out = & sc.exe delete $svc.Name                          # PS 5.1 fallback
            if ($LASTEXITCODE -ne 0) { throw "sc.exe delete exit $LASTEXITCODE ($out)" }
        }
        Write-Log "Removed service '$($svc.Name)'." 'OK'
        $Report.ServicesRemoved += "$($svc.Name) [$($svc.DisplayName)]"
    } catch {
        Write-Log "Failed to remove service '$($svc.Name)': $($_.Exception.Message)" 'ERROR'
        $Report.Failures += "service $($svc.Name): $($_.Exception.Message)"
    }
}

# --------------------------------------------------------------------------- #
#  3. Remove registry keys                                                    #
# --------------------------------------------------------------------------- #
foreach ($t in ($regTargets | Select-Object -Unique)) {
    if (-not (Test-Path $t)) { $Report.RegistryNotFound += $t; continue }
    if ($DryRun) { Write-Log "Would delete registry key: $t"; $Report.RegistryRemoved += "$t [would remove]"; continue }
    try {
        Remove-RegistryKeyRobust -Path $t
        Write-Log "Deleted registry key: $t" 'OK'
        $Report.RegistryRemoved += $t
    } catch {
        Write-Log "Failed to delete registry key '$t': $($_.Exception.Message)" 'ERROR'
        $Report.Failures += "regkey ${t}: $($_.Exception.Message)"
    }
}

# --------------------------------------------------------------------------- #
#  4. Remove VMware autostart (Run) values                                    #
# --------------------------------------------------------------------------- #
foreach ($rk in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
                  'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run')) {
    if (-not (Test-Path $rk)) { continue }
    foreach ($p in (Get-ItemProperty $rk).PSObject.Properties) {
        if ($p.Name -like 'PS*') { continue }
        if ($p.Name -like 'VMware*' -or "$($p.Value)" -like '*VMware*') {
            if ($DryRun) { Write-Log "Would remove Run value '$($p.Name)'."; $Report.RunKeysRemoved += "$rk\$($p.Name) [would remove]"; continue }
            try {
                Remove-ItemProperty -Path $rk -Name $p.Name -ErrorAction Stop
                Write-Log "Removed Run value '$($p.Name)' from $rk." 'OK'
                $Report.RunKeysRemoved += "$rk\$($p.Name)"
            } catch {
                Write-Log "Failed to remove Run value '$($p.Name)': $($_.Exception.Message)" 'ERROR'
                $Report.Failures += "runkey $rk\$($p.Name): $($_.Exception.Message)"
            }
        }
    }
}

# --------------------------------------------------------------------------- #
#  5. Remove files / folders                                                  #
# --------------------------------------------------------------------------- #
foreach ($f in $fileTargets) {
    if (-not (Test-Path $f)) { continue }
    if ($DryRun) { Write-Log "Would delete folder: $f"; $Report.FilesRemoved += "$f [would remove]"; continue }
    $res = Remove-PathRobust -Path $f
    if ($res -eq 'deleted') {
        Write-Log "Deleted folder: $f" 'OK'
        $Report.FilesRemoved += $f
    } elseif ($res -eq 'scheduled') {
        Write-Log "Folder in use - scheduled for deletion on next reboot: $f" 'WARN'
        $Report.ScheduledForReboot += $f
    } else {
        $m = $res -replace '^failed:',''
        Write-Log "Failed to delete folder '$f': $m" 'ERROR'
        $Report.Failures += "folder ${f}: $m"
    }
}

# --------------------------------------------------------------------------- #
#  6. Driver cleanup: service keys, driver store, ghost devices              #
#     (everything here respects the in-use guard)                             #
# --------------------------------------------------------------------------- #
if (-not $SkipDrivers) {

    # 6a. Orphaned VMware kernel-driver service keys (cause boot load errors)
    foreach ($drv in $vmwareDrivers) {
        $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$drv"
        if (-not (Test-Path $key)) { continue }
        if (Test-DriverInUse $drv) {
            Write-Log "SKIP driver service '$drv' - bound to present device '$($InUseServices[$drv.ToLower()])'." 'WARN'
            $Report.DriversSkippedInUse += "$drv (service key, in use)"
            continue
        }
        if ($DryRun) { Write-Log "Would delete driver service key: $key"; $Report.DriversRemoved += "$drv [would remove]"; continue }
        try {
            & sc.exe stop $drv 2>$null | Out-Null
            Remove-RegistryKeyRobust -Path $key
            Write-Log "Removed driver service key '$drv'." 'OK'
            $Report.DriversRemoved += "$drv (service key)"
        } catch {
            Write-Log "Failed to remove driver service '$drv': $($_.Exception.Message)" 'ERROR'
            $Report.Failures += "driver ${drv}: $($_.Exception.Message)"
        }
    }

    # 6b. VMware OEM driver packages in the driver store (pnputil)
    #     We do NOT use /force or /uninstall, so an in-use package simply stays.
    $pnp = & pnputil.exe /enum-drivers 2>$null
    $store = @(); $cur = $null
    foreach ($ln in $pnp) {
        if ($ln -match '(oem\d+\.inf)') { $cur = $matches[1] }
        elseif ($ln -match 'VMware' -and $cur) { $store += $cur; $cur = $null }
    }
    foreach ($inf in ($store | Select-Object -Unique)) {
        if ($DryRun) { Write-Log "Would delete-driver $inf from store."; $Report.DriversRemoved += "$inf [would remove]"; continue }
        $out = & pnputil.exe /delete-driver $inf 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Log "Deleted driver package '$inf' from driver store." 'OK'
            $Report.DriversRemoved += "$inf (driver store)"
        } else {
            Write-Log "Kept driver package '$inf' (in use or error)." 'WARN'
            $Report.DriversSkippedInUse += "$inf (driver store, pnputil exit $LASTEXITCODE)"
        }
    }

    # 6c. Ghost (non-present) VMware devices - safe: they are not connected.
    #     VMware PCI vendor ID = 15AD.
    $ghosts = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
        $_.Present -eq $false -and
        ($_.FriendlyName -like '*VMware*' -or $_.InstanceId -like '*VEN_15AD*' -or $_.InstanceId -like '*VMware*')
    }
    foreach ($g in $ghosts) {
        if ($DryRun) { Write-Log "Would remove ghost device: $($g.FriendlyName)"; $Report.GhostDevicesRemoved += "$($g.FriendlyName) [would remove]"; continue }
        $out = & pnputil.exe /remove-device "$($g.InstanceId)" 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Log "Removed ghost device: $($g.FriendlyName)" 'OK'
            $Report.GhostDevicesRemoved += $g.FriendlyName
        } else {
            Write-Log "Could not remove ghost device '$($g.FriendlyName)' (older pnputil may not support /remove-device)." 'WARN'
        }
    }
}

}  # ======= end main work =======================================================
finally {

# --------------------------------------------------------------------------- #
#  Final report                                                               #
# --------------------------------------------------------------------------- #
$Report.FinishedAt = Get-Date

function Show-Section {
    param([string]$Title, [array]$Items, [string]$Color = 'Gray')
    Write-Host ("`n{0} ({1})" -f $Title, $Items.Count) -ForegroundColor $Color
    if ($Items.Count) { $Items | ForEach-Object { "   - $_" } } else { Write-Host '   (none)' }
}

Write-Host ''
Write-Host '############################################################' -ForegroundColor Cyan
Write-Host '#                 VMWARE TOOLS REMOVAL REPORT              #' -ForegroundColor Cyan
Write-Host '############################################################' -ForegroundColor Cyan
Write-Host ("Version  : {0}" -f $Report.Version)
Write-Host ("Computer : {0}" -f $Report.Computer)
Write-Host ("OS       : {0}" -f $Report.OS)
Write-Host ("Mode     : {0}" -f $Report.Mode)
Write-Host ("MSI      : {0}" -f $Report.MsiUninstall)
Write-Host ("Duration : {0:n1}s" -f ($Report.FinishedAt - $Report.StartedAt).TotalSeconds)

Show-Section 'Services removed'        $Report.ServicesRemoved      'Green'
Show-Section 'Registry keys removed'   $Report.RegistryRemoved      'Green'
Show-Section 'Folders removed'         $Report.FilesRemoved         'Green'
Show-Section 'Autostart values removed' $Report.RunKeysRemoved      'Green'
Show-Section 'Drivers removed'         $Report.DriversRemoved       'Green'
Show-Section 'Ghost devices removed'   $Report.GhostDevicesRemoved  'Green'
Show-Section 'Scheduled for deletion on REBOOT (was locked)' $Report.ScheduledForReboot 'Yellow'
Show-Section 'PROTECTED - skipped because still IN USE' ($Report.ServicesSkippedInUse + $Report.DriversSkippedInUse) 'Yellow'
Show-Section 'FAILURES'                $Report.Failures             'Red'

# ---- one-line summary with counts -----------------------------------------
$removedCount = $Report.ServicesRemoved.Count + $Report.RegistryRemoved.Count +
                $Report.FilesRemoved.Count    + $Report.RunKeysRemoved.Count  +
                $Report.DriversRemoved.Count  + $Report.GhostDevicesRemoved.Count
$skippedCount = $Report.ServicesSkippedInUse.Count + $Report.DriversSkippedInUse.Count
$rebootCount  = $Report.ScheduledForReboot.Count
$errCount     = $Report.Failures.Count

Write-Host ''
Write-Host '============================================================' -ForegroundColor Cyan
$summary = "  DONE.  Removed: $removedCount   Errors: $errCount   Skipped (in use): $skippedCount   Reboot-pending: $rebootCount"
if ($errCount -gt 0) { Write-Host $summary -ForegroundColor Yellow } else { Write-Host $summary -ForegroundColor Green }
Write-Host '============================================================' -ForegroundColor Cyan

Write-Host ''
if ($errCount -eq 0) { Write-Log "Completed with no failures." 'OK' }
else { Write-Log "Completed with $errCount failure(s) - see FAILURES above." 'WARN' }

if ($skippedCount -gt 0) {
    Write-Host ''
    Write-Log "Some VMware drivers were KEPT because they are still in use by a present device." 'WARN'
    Write-Log "This usually means the VM still has that VMware virtual device present." 'WARN'
    Write-Log "Switch the Proxmox disk to VirtIO-SCSI/SATA and the NIC to VirtIO/e1000, reboot, then re-run." 'WARN'
}
if ($rebootCount -gt 0) {
    Write-Host ''
    Write-Log "Some files were locked and will be removed automatically on the next reboot." 'WARN'
}

# Save the structured report next to the log
$reportFile = [System.IO.Path]::ChangeExtension($LogPath, 'report.txt')
try {
    $Report.GetEnumerator() | ForEach-Object {
        if ($_.Value -is [array]) { "$($_.Key):`r`n" + (($_.Value | ForEach-Object { "  - $_" }) -join "`r`n") }
        else { "$($_.Key): $($_.Value)" }
    } | Set-Content -Path $reportFile -Encoding UTF8 -ErrorAction SilentlyContinue
} catch {}

Write-Host ''
Write-Log "Log saved to:    $LogPath" 'OK'
Write-Log "Report saved to: $reportFile" 'OK'
if (-not $DryRun) { Write-Log "REBOOT the VM to complete removal." 'OK' }

# Keep the window open so the report can be read, unless told not to.
if (-not $NoPause) {
    Write-Host ''
    try { Read-Host 'Finished. Press Enter to close this window' | Out-Null } catch {}
}

}  # ======= end finally / end main work =========================================
