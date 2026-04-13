#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Automates the manual re-enrollment of a Hybrid Azure AD Joined Windows 10/11 PC to Intune 
    without losing current configurations or deployed apps.

.DESCRIPTION
    Based on Maxime Rastello's guide. This script:
    1. Gathers stale Intune Enrollment IDs (GUIDs).
    2. Deletes stale scheduled tasks and their folder structure.
    3. Deletes stale registry keys matching the Enrollment IDs.
    4. Deletes the Intune MDM certificates from the local machine store.
    5. Triggers deviceenroller.exe natively as SYSTEM (bypassing the need for PSExec).

.PARAMETER IsAVD
    Switch parameter. Use this if you are running this on an Azure Virtual Desktop (AVD) 
    multi-session host. It changes the enrollment argument to use Device Credentials.

.EXAMPLE
    .\Invoke-IntuneReenrollment.ps1
    Runs the standard re-enrollment for Windows 10/11 Enterprise.

.EXAMPLE
    .\Invoke-IntuneReenrollment.ps1 -IsAVD
    Runs the re-enrollment specifically for AVD Enterprise Multi-session environments.
#>

[CmdletBinding()]
param (
    [switch]$IsAVD
)

Write-Host "Starting Intune Re-enrollment Cleanup..." -ForegroundColor Cyan

# 1. Gather Enrollment IDs (from Registry and Task Scheduler paths)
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
    Write-Warning "No Intune Enrollment IDs found. The device may already be clean, or check paths manually."
} else {
    Write-Host "Found Enrollment IDs: $($enrollmentIDs -join ', ')" -ForegroundColor Green
}

# 2 & 3. Delete Stale Scheduled Tasks and Registry Keys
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
    Write-Host "Cleaning up tasks and registry for ID: $id" -ForegroundColor Yellow
    
    # Clean Scheduled Tasks
    $taskPath = "\Microsoft\Windows\EnterpriseMgmt\$id\"
    Get-ScheduledTask -TaskPath $taskPath -ErrorAction SilentlyContinue | Unregister-ScheduledTask -Confirm:$false -ErrorAction SilentlyContinue
    
    $taskFolder = "$env:windir\System32\Tasks\Microsoft\Windows\EnterpriseMgmt\$id"
    if (Test-Path $taskFolder) { 
        Remove-Item -Path $taskFolder -Recurse -Force -ErrorAction SilentlyContinue 
    }

    # Clean Registry Keys
    foreach ($basePath in $regPaths) {
        $keyPath = "$basePath\$id"
        if (Test-Path $keyPath) {
            Remove-Item -Path $keyPath -Recurse -Force -ErrorAction SilentlyContinue
            Write-Verbose "Removed Registry Key: $keyPath"
        }
    }
}

# Fix for common "Bad request 400" error mentioned in community comments
$mmpcFlagPath = "HKLM:\SOFTWARE\Microsoft\Enrollments"
$mmpcFlagName = "MmpcEnrollmentFlag"
$flagKey = Get-ItemProperty -Path $mmpcFlagPath -Name $mmpcFlagName -ErrorAction SilentlyContinue
if ($null -ne $flagKey) {
    Write-Host "Setting MmpcEnrollmentFlag to 0 to prevent 0x80190190 errors..." -ForegroundColor Yellow
    Set-ItemProperty -Path $mmpcFlagPath -Name $mmpcFlagName -Value 0
}

# 4. Delete Intune Certificates
Write-Host "Removing Intune MDM Certificates..." -ForegroundColor Yellow
$certs = Get-ChildItem -Path Cert:\LocalMachine\My | Where-Object {
    $_.Issuer -match "Microsoft Intune MDM Device CA" -or $_.Issuer -match "SC_Online_Issuing"
}

if ($certs) {
    $certs | Remove-Item -Force -ErrorAction SilentlyContinue
    Write-Host "Certificates removed." -ForegroundColor Green
} else {
    Write-Host "No Intune certificates found." -ForegroundColor Gray
}

# 5. Restart the enrollment process as SYSTEM
$Command = "$env:windir\system32\deviceenroller.exe"
$Args = if ($IsAVD) { "/c /AutoEnrollMDMUsingAADDeviceCredential" } else { "/c /AutoEnrollMDM" }

Write-Host "Executing '$Command $Args' as NT AUTHORITY\SYSTEM..." -ForegroundColor Cyan

# Create a temporary scheduled task to run as SYSTEM natively
$TaskName = "TempIntuneReenroll_$(Get-Random)"
$Action = New-ScheduledTaskAction -Execute $Command -Argument $Args
$Principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$Task = New-ScheduledTask -Action $Action -Principal $Principal

try {
    Register-ScheduledTask -TaskName $TaskName -InputObject $Task -Force | Out-Null
    Start-ScheduledTask -TaskName $TaskName
    
    # Wait briefly for execution
    Start-Sleep -Seconds 5
    
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false | Out-Null
    Write-Host "Enrollment command successfully triggered!" -ForegroundColor Green
    Write-Host "Please wait a minute or two, then open Windows Settings -> Accounts -> Access work or school to verify." -ForegroundColor Cyan
} catch {
    Write-Error "Failed to execute the SYSTEM task: $_"
}