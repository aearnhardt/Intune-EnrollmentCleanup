#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Re-enrolls a Hybrid Azure AD Joined Windows 10/11 PC to Intune the lazy-smart way—configs and apps stay 
    put; only the stale enrollment baggage gets the boot.

.DESCRIPTION
    Standing on the shoulders of Maxime Rastello's guide (send that person good karma). This script:
    1. Rounds up stale Intune Enrollment IDs (GUIDs) from the registry and Task Scheduler—if it quacks like a GUID, we list it.
    2. Deletes scheduled tasks that still think yesterday's enrollment is today's news, folders included.
    3. Deletes registry keys tied to those IDs so Windows stops hoarding digital participation trophies.
    4. Removes Intune MDM certs from LocalMachine\My; trust, but verify… then delete.
    5. Launches deviceenroller.exe as SYSTEM via a throwaway scheduled task, because borrowing SYSTEM's keys 
       beats explaining PSExec to your future self at 2 a.m.

.PARAMETER IsAVD
    Use on Azure Virtual Desktop multi-session hosts. Flips the enrollment switch to Device Credentials so 
    the host enrolls like a fleet citizen, not like seventeen laptops in a trench coat.

.EXAMPLE
    .\Invoke-IntuneEnrollment.ps1
    Standard re-enrollment for Windows 10/11 Enterprise—no sprinkles, no nonsense.

.EXAMPLE
    .\Invoke-IntuneEnrollment.ps1 -IsAVD
    Same cleanup, AVD multi-session flavor: more desks, one dignified enrollment path.

.NOTES
    Author : aearnhardt
    Date   : 2026-04-13
#>

[CmdletBinding()]
param (
    [switch]$IsAVD
)

Write-Host "Starting Intune re-enrollment cleanup—please keep arms inside the MDM vehicle." -ForegroundColor Cyan

# 1. Enrollment ID safari: registry first, then Task Scheduler (GUIDs only; we are not here for random folders)
$enrollmentIDs = @()

$regIDs = Get-ChildItem -Path "HKLM:\SOFTWARE\Microsoft\Enrollments" -ErrorAction SilentlyContinue | 
    Where-Object { $_.PSChildName -match '^[A-F0-9]{8}-([A-F0-9]{4}-){3}[A-F0-9]{12}$' } | 
    Select-Object -ExpandProperty PSChildName

if ($regIDs) { $enrollmentIDs += $regIDs }

$tasksPath = "$env:windir\System32\Tasks\Microsoft\Windows\EnterpriseMgmt"
if (Test-Path $tasksPath) {
    $taskIDs = Get-ChildItem -Path $tasksPath | 
        Where-Object { $_.Name -match '^[A-F0-9]{8}-([A-F0-9]{4}-){3}[A-F0-9]{12}$' } | 
        Select-Object -ExpandProperty Name
    
    if ($taskIDs) { $enrollmentIDs += $taskIDs }
}

$enrollmentIDs = $enrollmentIDs | Select-Object -Unique

if ($enrollmentIDs.Count -eq 0) {
    Write-Warning "No Intune enrollment IDs found—either this box is already tidy, or the gremlins moved house; verify paths if you expected drama."
} else {
    Write-Host "Found enrollment IDs (the usual suspects): $($enrollmentIDs -join ', ')" -ForegroundColor Green
}

# 2 & 3. Uninvite stale tasks and registry keys—RSVP revoked, no refunds
$regPaths = @(
    "HKLM:\SOFTWARE\Microsoft\Enrollments",
    "HKLM:\SOFTWARE\Microsoft\Enrollments\Status",
    "HKLM:\SOFTWARE\Microsoft\EnterpriseResourceManager\Tracked",
    "HKLM:\SOFTWARE\Microsoft\PolicyManager\AdmxInstalled",
    "HKLM:\SOFTWARE\Microsoft\PolicyManager\Providers",
    "HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Accounts",
    "HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Logger",
    "HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Sessions"
)

foreach ($id in $enrollmentIDs) {
    Write-Host "Politely escorting tasks and registry bits off the premises for ID: $id" -ForegroundColor Yellow
    
    # Scheduled tasks: unregister first, then delete the on-disk folder so nothing stages a comeback tour
    $taskPath = "\Microsoft\Windows\EnterpriseMgmt\$id\"
    Get-ScheduledTask -TaskPath $taskPath -ErrorAction SilentlyContinue | Unregister-ScheduledTask -Confirm:$false -ErrorAction SilentlyContinue
    
    $taskFolder = "$env:windir\System32\Tasks\Microsoft\Windows\EnterpriseMgmt\$id"
    if (Test-Path $taskFolder) { 
        Remove-Item -Path $taskFolder -Recurse -Force -ErrorAction SilentlyContinue 
    }

    # Registry: same ID, many hives—think of it as decluttering several junk drawers at once
    foreach ($basePath in $regPaths) {
        $keyPath = "$basePath\$id"
        if (Test-Path $keyPath) {
            Remove-Item -Path $keyPath -Recurse -Force -ErrorAction SilentlyContinue
            Write-Verbose "Removed Registry Key: $keyPath"
        }
    }
}

# Community wisdom: tame the "Bad request 400" gremlin by nudging MmpcEnrollmentFlag back to zero
$mmpcFlagPath = "HKLM:\SOFTWARE\Microsoft\Enrollments"
$mmpcFlagName = "MmpcEnrollmentFlag"
$flagKey = Get-ItemProperty -Path $mmpcFlagPath -Name $mmpcFlagName -ErrorAction SilentlyContinue
if ($null -ne $flagKey) {
    Write-Host "Setting MmpcEnrollmentFlag to 0 so 0x80190190 does not crash the enrollment afterparty..." -ForegroundColor Yellow
    Set-ItemProperty -Path $mmpcFlagPath -Name $mmpcFlagName -Value 0
}

# 4. Certificates: if the issuer screams Intune/SC_Online, it is not collectible—recycle responsibly
Write-Host "Peeling Intune MDM certificates off LocalMachine\My..." -ForegroundColor Yellow
$certs = Get-ChildItem -Path Cert:\LocalMachine\My | Where-Object {
    $_.Issuer -match "Microsoft Intune MDM Device CA" -or $_.Issuer -match "SC_Online_Issuing"
}

if ($certs) {
    $certs | Remove-Item -Force -ErrorAction SilentlyContinue
    Write-Host "Certificates gone; the trust store breathes easier." -ForegroundColor Green
} else {
    Write-Host "No Intune certificates found—either already clean or never invited to the party." -ForegroundColor Gray
}

# 5. Ask SYSTEM to press the enrollment button (we are merely the scheduler of schedulers)
$Command = "$env:windir\system32\deviceenroller.exe"
$Args = if ($IsAVD) { "/c /AutoEnrollMDMUsingAADDeviceCredential" } else { "/c /AutoEnrollMDM" }

Write-Host "Borrowing NT AUTHORITY\SYSTEM's shoes to run: '$Command $Args'..." -ForegroundColor Cyan

# Disposable scheduled task: the polite way to become SYSTEM for five seconds without a career change
$TaskName = "TempIntuneReenroll_$(Get-Random)"
$Action = New-ScheduledTaskAction -Execute $Command -Argument $Args
$Principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$Task = New-ScheduledTask -Action $Action -Principal $Principal

try {
    Register-ScheduledTask -TaskName $TaskName -InputObject $Task -Force | Out-Null
    Start-ScheduledTask -TaskName $TaskName
    
    # Give deviceenroller a moment—it is doing real work, not just thinking about lunch
    Start-Sleep -Seconds 5
    
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false | Out-Null
    Write-Host "Enrollment kickoff sent; if nothing happens, blame DNS.  It's never DNS, it is ALWAYS DNS." -ForegroundColor Green
    Write-Host "Coffee break (1–2 min), then Settings -> Accounts -> Access work or school to confirm it re-joined." -ForegroundColor Cyan
} catch {
    Write-Error "Failed to execute the SYSTEM task: $_"
}